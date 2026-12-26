import Testing
import AppKit
import AVFoundation
import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import os
import UniformTypeIdentifiers
@testable import Aagedal_Photo_Agent

@Suite("Full-screen image presentation filesystem boundary")
struct FullScreenImagePresentationFactsServiceTests {
    @Test("a complete immutable presentation snapshot is read away from MainActor")
    @MainActor
    func completeSnapshotRunsOffMainActor() async {
        let imageURL = URL(fileURLWithPath: "/virtual/presentation.raw")
        let requestID = UUID()
        var cameraRaw = CameraRawSettings()
        cameraRaw.exposure2012 = 1.25
        let expected = FullScreenImagePresentationFactsAccess.Snapshot(
            sidecarCameraRaw: cameraRaw,
            sidecarOrientation: 8,
            fileOrientation: 6,
            pixelWidth: 6_000,
            pixelHeight: 4_000
        )
        let probe = FullScreenImagePresentationFactsAccessProbe(snapshot: expected)
        let service = FullScreenImagePresentationFactsService(access: .init(read: probe.read))

        let result = await Task {
            await service.load(imageURL: imageURL, requestID: requestID)
        }.value

        #expect(result == .loaded(FullScreenImagePresentationFacts(
            requestID: requestID,
            imageURL: imageURL,
            sidecarCameraRaw: cameraRaw,
            sidecarOrientation: 8,
            fileOrientation: 6,
            pixelWidth: 6_000,
            pixelHeight: 4_000
        )))
        #expect(probe.invocationCount == 1)
        #expect(!probe.ranOnMainThread)
    }

    @Test("pre-cancellation performs no synchronous presentation read")
    func preCancellation() async {
        let requestID = UUID()
        let probe = FullScreenImagePresentationFactsAccessProbe(snapshot: .empty)
        let service = FullScreenImagePresentationFactsService(access: .init(read: probe.read))
        let task = Task {
            await Task.yield()
            return await service.load(
                imageURL: URL(fileURLWithPath: "/virtual/cancelled.raw"),
                requestID: requestID
            )
        }
        task.cancel()

        #expect(await task.value == .cancelledBeforeRead(requestID: requestID))
        #expect(probe.invocationCount == 0)
    }

    @Test("cancellation during a non-preemptible presentation read is explicit")
    func cancellationAfterRead() async {
        let imageURL = URL(fileURLWithPath: "/virtual/slow.raw")
        let requestID = UUID()
        let service = FullScreenImagePresentationFactsService(access: .init { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return .empty
        })

        let result = await Task {
            await service.load(imageURL: imageURL, requestID: requestID)
        }.value

        #expect(result == .cancelledAfterRead(requestID: requestID, imageURL: imageURL))
    }

    @Test("full-screen view awaits the service and rejects stale publication")
    func fullScreenViewSourceContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Views/Browser/FullScreenImageView.swift"
            ),
            encoding: .utf8
        )
        let functionStart = try #require(source.range(of: "private func loadImage() async"))
        let functionSource = String(source[functionStart.lowerBound...])

        #expect(functionSource.contains("await FullScreenImagePresentationFactsService.shared.load("))
        #expect(functionSource.contains("self.presentationFactsRequestID == presentationFactsRequestID"))
        #expect(functionSource.contains("renderGeneration == expectedGeneration"))
        #expect(!functionSource.contains("XMPSidecarService().loadSidecar(for: url)"))
        #expect(!functionSource.contains("CGImageSourceCreateWithURL(url as CFURL, nil)"))
    }

    @Test("browser retina pre-cache awaits immutable facts and rejects stale selection work")
    func browserRetinaPreCacheSourceContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/ViewModels/BrowserViewModel.swift"
            ),
            encoding: .utf8
        )
        let functionStart = try #require(source.range(of: "private func preCacheSelectedRetinaImage()"))
        let functionEnd = try #require(source.range(
            of: "    private struct ImageFilterContext",
            range: functionStart.upperBound..<source.endIndex
        ))
        let functionSource = String(source[functionStart.lowerBound..<functionEnd.lowerBound])

        #expect(functionSource.contains("await presentationFactsService.load("))
        #expect(functionSource.contains("self.retinaPreCacheRequestID == requestID"))
        #expect(functionSource.contains("self.selectedImageIDs.contains(url)"))
        #expect(!functionSource.contains("FullScreenImageCache.displayOrientation("))
        #expect(!functionSource.contains("XMPSidecarService().loadSidecar("))
    }

    @Test("Compare awaits the same serialized facts boundary before committed renders")
    func comparisonWorkspaceSourceContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Views/Browser/ComparisonWorkspaceView.swift"
            ),
            encoding: .utf8
        )
        let functionStart = try #require(source.range(of: "    private func startLoading()"))
        let functionEnd = try #require(source.range(
            of: "    private func setLayout(",
            range: functionStart.upperBound..<source.endIndex
        ))
        let functionSource = String(source[functionStart.lowerBound..<functionEnd.lowerBound])

        #expect(functionSource.contains("await FullScreenImagePresentationFactsService.shared.load("))
        #expect(functionSource.contains("facts.requestID == requestID"))
        #expect(functionSource.contains("facts.imageURL == image.url"))
        #expect(functionSource.contains("try Task.checkCancellation()"))
        #expect(!functionSource.contains("XMPSidecarService().loadSidecar("))
    }
}

private extension FullScreenImagePresentationFactsAccess.Snapshot {
    nonisolated static let empty = Self(
        sidecarCameraRaw: nil,
        sidecarOrientation: nil,
        fileOrientation: nil,
        pixelWidth: nil,
        pixelHeight: nil
    )
}

/// Prefetch tests need their own budget: the shared coordinator splits its allowance across every
/// live cache in the test process and cancels prefetch on system memory pressure, so on a small CI
/// runner a full suite run can leave these caches an item limit of zero.
private nonisolated func isolatedPrefetchCoordinator() -> ImageMemoryCoordinator {
    ImageMemoryCoordinator(availableMemory: { 8 * 1_024 * 1_024 * 1_024 }, observesSystemPressure: false)
}

private nonisolated final class PrefetchPreparationProbe: @unchecked Sendable {
    let entered = AsyncStream<Void>.makeStream()
    let release = DispatchSemaphore(value: 0)
    private let blockedURL: URL
    private let lock = NSLock()
    private var observedMainThread = false
    private var decoded: [URL] = []

    init(blockedURL: URL) { self.blockedURL = blockedURL }

    func read(url: URL, settings: CameraRawSettings?, orientation: Int?, isEdited: Bool) -> FullScreenPrefetchPreparationService.Snapshot {
        lock.withLock { observedMainThread = observedMainThread || Thread.isMainThread }
        if url == blockedURL {
            entered.continuation.yield(())
            #expect(release.wait(timeout: .now() + 10) == .success)
        }
        return .init(settings: settings, cacheOrientation: orientation, decodeOrientation: orientation ?? 1)
    }

    func recordDecode(_ url: URL) { lock.withLock { decoded.append(url) } }
    var decodedURLs: [URL] { lock.withLock { decoded } }
    var readOnMainThread: Bool { lock.withLock { observedMainThread } }
}

private nonisolated final class FullScreenImagePresentationFactsAccessProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let snapshot: FullScreenImagePresentationFactsAccess.Snapshot
    private var count = 0
    private var observedMainThread = false

    init(snapshot: FullScreenImagePresentationFactsAccess.Snapshot) {
        self.snapshot = snapshot
    }

    func read(imageURL: URL) -> FullScreenImagePresentationFactsAccess.Snapshot {
        _ = imageURL
        lock.withLock {
            count += 1
            observedMainThread = observedMainThread || Thread.isMainThread
        }
        return snapshot
    }

    var invocationCount: Int { lock.withLock { count } }
    var ranOnMainThread: Bool { lock.withLock { observedMainThread } }
}

@Suite("FullScreenImageCache")
struct FullScreenImageCacheTests {
    @Test("Slow speculative sidecar reads leave MainActor free and cannot publish after revocation",
          arguments: ["clear", "suppress", "invalidate", "invalidateEdited"])
    @MainActor
    func revokedPrefetchPreparation(action: String) async throws {
        let url = try makeTempPNG()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let pixels = try #require(FullScreenImageCache.loadDownsampled(from: url, maxPixelSize: 256))
        let probe = PrefetchPreparationProbe(blockedURL: url)
        defer { probe.release.signal() }
        let service = FullScreenPrefetchPreparationService(read: probe.read)
        let cache = FullScreenImageCache(memoryCoordinator: isolatedPrefetchCoordinator(), previewDecoder: { url, _, _, _ in
            probe.recordDecode(url)
            return pixels
        }, prefetchPreparationService: service)
        let placeholder = URL(fileURLWithPath: "/virtual/prefetch-placeholder.jpg")
        cache.startPrefetch(currentIndex: 0, images: [placeholder, url], direction: .forward,
                            screenMaxPx: 256, isEdited: true, orientationForURL: { _ in 1 })
        for await _ in probe.entered.stream { break }
        MainActor.assertIsolated()
        #expect(!probe.readOnMainThread)
        switch action {
        case "clear": cache.clearAll()
        case "suppress": cache.setPrefetchSuppressed(true)
        case "invalidate": cache.invalidateImage(for: url)
        default: cache.invalidateEditedImage(for: url)
        }
        probe.release.signal()
        // The serial filesystem boundary drains the blocked read before assertions.
        _ = await service.prepare(url: placeholder, settings: nil, orientation: nil, isEdited: false)
        #expect(await cache.awaitPrefetchedImage(for: url, orientation: 1, renderToken: "none", isEdited: true) == nil)
        #expect(probe.decodedURLs.isEmpty)
        #expect(cache.cachedImage(for: url, orientation: 1, renderToken: "none", isEdited: true) == nil)
    }

    @Test("New navigation revokes an old blocked preparation and keeps its own decode")
    @MainActor
    func newerPrefetchPreparationWins() async throws {
        let url = try makeTempPNG()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let pixels = try #require(FullScreenImageCache.loadDownsampled(from: url, maxPixelSize: 256))
        let oldURL = URL(fileURLWithPath: "/virtual/old-prefetch.jpg")
        let probe = PrefetchPreparationProbe(blockedURL: oldURL)
        defer { probe.release.signal() }
        let service = FullScreenPrefetchPreparationService(read: probe.read)
        let cache = FullScreenImageCache(memoryCoordinator: isolatedPrefetchCoordinator(), previewDecoder: { url, _, _, _ in
            probe.recordDecode(url)
            return pixels
        }, prefetchPreparationService: service)
        let placeholder = URL(fileURLWithPath: "/virtual/prefetch-placeholder.jpg")
        cache.startPrefetch(currentIndex: 0, images: [placeholder, oldURL], direction: .forward, screenMaxPx: 256)
        for await _ in probe.entered.stream { break }
        cache.startPrefetch(currentIndex: 0, images: [placeholder, url], direction: .forward, screenMaxPx: 256)
        probe.release.signal()
        #expect(await cache.awaitPrefetchedImage(for: url) != nil)
        #expect(probe.decodedURLs == [url])
        #expect(await cache.awaitPrefetchedImage(for: oldURL) == nil)
    }

    @Test("Concurrent foreground readers reuse prefetch across fast publication and task retirement")
    func concurrentPrefetchPublicationReaders() async throws {
        let url = try makeTempPNG()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let pixels = try #require(FullScreenImageCache.loadDownsampled(from: url, maxPixelSize: 256))
        let probe = PrefetchPreparationProbe(blockedURL: URL(fileURLWithPath: "/virtual/unused-block.jpg"))
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let readerStarted = AsyncStream<Void>.makeStream()
        let cache = FullScreenImageCache(memoryCoordinator: isolatedPrefetchCoordinator(), previewDecoder: { url, _, _, _ in
            probe.recordDecode(url)
            entered.continuation.yield(())
            for await _ in release.stream { break }
            return pixels
        }, prefetchPreparationService: FullScreenPrefetchPreparationService(read: probe.read))
        let placeholder = URL(fileURLWithPath: "/virtual/prefetch-placeholder.jpg")
        cache.startPrefetch(currentIndex: 0, images: [placeholder, url], direction: .forward, screenMaxPx: 256)
        for await _ in entered.stream { break }
        let readerCount = 12
        await withTaskGroup(of: CGImage?.self) { group in
            for _ in 0..<readerCount {
                group.addTask {
                    readerStarted.continuation.yield(())
                    return await cache.awaitPrefetchedImage(for: url)
                }
            }
            var started = 0
            for await _ in readerStarted.stream {
                started += 1
                if started == readerCount { break }
            }
            release.continuation.yield(())
            release.continuation.finish()
            var received = 0
            for await image in group {
                #expect(image?.width == pixels.width)
                #expect(image?.height == pixels.height)
                received += 1
            }
            #expect(received == readerCount)
        }
        // Exercise reuse after the decode task has already retired as well.
        #expect(await cache.awaitPrefetchedImage(for: url) != nil)
        #expect(probe.decodedURLs == [url])
        entered.continuation.finish()
        readerStarted.continuation.finish()
    }

    @Test("Bounded prefetch windows preserve whole-folder targets and their priority")
    func boundedPrefetchWindowTargets() throws {
        let directions: [FullScreenImageCache.NavigationDirection] = [.forward, .backward, .none]
        for imageCount in [1, 2, 5, 9, 50_000] {
            let indices = Set([0, min(1, imageCount - 1), imageCount / 2, max(0, imageCount - 2), imageCount - 1])
            for currentIndex in indices {
                let window = try #require(FullScreenImageCache.prefetchWindow(
                    currentIndex: currentIndex, imageCount: imageCount
                ))
                #expect(window.count <= 9)
                #expect(window.contains(currentIndex))
                for direction in directions {
                    for itemLimit in 0...6 {
                        let fullTargets = FullScreenImageCache.prefetchTargetIndices(
                            currentIndex: currentIndex, imageCount: imageCount,
                            direction: direction, itemLimit: itemLimit
                        )
                        let windowTargets = FullScreenImageCache.prefetchTargetIndices(
                            currentIndex: currentIndex - window.lowerBound, imageCount: window.count,
                            direction: direction, itemLimit: itemLimit
                        ).map { $0 + window.lowerBound }
                        #expect(windowTargets == fullTargets)
                    }
                }
            }
        }
        #expect(FullScreenImageCache.prefetchWindow(currentIndex: 0, imageCount: 0) == nil)
        #expect(FullScreenImageCache.prefetchWindow(currentIndex: -1, imageCount: 10) == nil)
        #expect(FullScreenImageCache.prefetchWindow(currentIndex: 10, imageCount: 10) == nil)
    }

    @Test("Prefetch priorities retain navigation direction and memory admission limits")
    func prefetchPriorities() {
        #expect(FullScreenImageCache.prefetchTargetIndices(
            currentIndex: 4, imageCount: 9, direction: .forward, itemLimit: 6
        ) == [5, 6, 7, 8, 3, 2])
        #expect(FullScreenImageCache.prefetchTargetIndices(
            currentIndex: 4, imageCount: 9, direction: .backward, itemLimit: 6
        ) == [3, 2, 1, 0, 5, 6])
        #expect(FullScreenImageCache.prefetchTargetIndices(
            currentIndex: 4, imageCount: 9, direction: .none, itemLimit: 6
        ) == [5, 3, 6, 2, 7, 1])
        #expect(FullScreenImageCache.prefetchTargetIndices(
            currentIndex: 4, imageCount: 9, direction: .forward, itemLimit: 2
        ) == [5, 6])
    }


    @Test("Auto explicitly opts into the newest supported Apple RAW decoder")
    func automaticRAWDecoderSelection() {
        #expect(RAWDecoderVersionPreference.auto.selectedDecoder(in: ["8", "9", "7"]) == "9")
        #expect(RAWDecoderVersionPreference.auto.selectedDecoder(in: ["9", "8", "7"]) == "9")
        #expect(RAWDecoderVersionPreference.auto.selectedDecoder(in: ["8", "7"]) == "8")
        #expect(RAWDecoderVersionPreference.auto.selectedDecoder(in: ["9", "10", "8"]) == "10")
        #expect(RAWDecoderVersionPreference.auto.selectedDecoder(in: []) == nil)
    }

    @Test("Decoder pins match actual Apple RAW and DNG identifiers exactly")
    func pinnedRAWDecoderSelection() {
        // The macOS 27 SDK marks the version 9 constants macOS 27-only (deployment target is 26).
        if #available(macOS 27.0, *) {
            #expect(RAWDecoderVersionPreference.v8.selectedDecoder(in: [CIRAWDecoderVersion.version9.rawValue, CIRAWDecoderVersion.version8.rawValue]) == CIRAWDecoderVersion.version8.rawValue)
            #expect(RAWDecoderVersionPreference.v9.selectedDecoder(in: [CIRAWDecoderVersion.version8DNG.rawValue, CIRAWDecoderVersion.version9DNG.rawValue]) == CIRAWDecoderVersion.version9DNG.rawValue)
        }
        #expect(RAWDecoderVersionPreference.v8.selectedDecoder(in: ["9", "8"]) == "8")
        #expect(RAWDecoderVersionPreference.v9.selectedDecoder(in: ["8.dng", "9.dng"]) == "9.dng")
        #expect(RAWDecoderVersionPreference.v8.selectedDecoder(in: ["9.dng", "8.dng"]) == "8.dng")
        #expect(RAWDecoderVersionPreference.v7.selectedDecoder(in: ["8", "7"]) == "7")
        #expect(RAWDecoderVersionPreference.v6.selectedDecoder(in: ["8.dng", "6.dng"]) == "6.dng")
        #expect(RAWDecoderVersionPreference.v9.selectedDecoder(in: ["19", "9"]) == "9")
    }

    @Test("Unavailable pinned decoders fall back to the newest supported file decoder")
    func unsupportedRAWDecoderSelection() {
        #expect(RAWDecoderVersionPreference.v9.selectedDecoder(in: ["7", "8"]) == "8")
        #expect(RAWDecoderVersionPreference.v8.selectedDecoder(in: ["7", "9"]) == "9")
        #expect(RAWDecoderVersionPreference.v9.selectedDecoder(in: ["8.dng"]) == "8.dng")
        #expect(RAWDecoderVersionPreference.v9.selectedDecoder(in: []) == nil)
    }

    @Test("undersized primary and prefetched cache hits cannot finish a larger display request")
    @MainActor
    func undersizedCacheHit() async throws {
        let url = try makeTempPNG(width: 120, height: 80)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let image = try #require(FullScreenImageCache.loadFullResolution(from: url))
        let cache = FullScreenImageCache()
        cache.store(image, for: url, orientation: 6, renderToken: "edited", isEdited: true)
        #expect(cache.cachedImage(for: url, orientation: 6, renderToken: "edited", isEdited: true, minimumPixelSize: 120) != nil)
        #expect(cache.cachedImage(for: url, orientation: 6, renderToken: "edited", isEdited: true, minimumPixelSize: 960) == nil)
        #expect(await cache.awaitPrefetchedImage(for: url, orientation: 6, renderToken: "edited", isEdited: true, minimumPixelSize: 960) == nil)
        // A larger request must not evict a valid smaller-display cache entry.
        #expect(cache.cachedImage(for: url, orientation: 6, renderToken: "edited", isEdited: true) != nil)
    }

    @Test("RAW thumbnail fallback requires real pixels and skips decoding adequate previews")
    func rawPreviewResolution() throws {
        let url = try makeTempPNG(width: 120, height: 80)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let full = try #require(FullScreenImageCache.loadFullResolution(from: url))
        let small = try #require(FullScreenImageCache.loadDownsampled(from: url, maxPixelSize: 30))
        var decodes = 0
        let upgraded = FullScreenImageCache.resolvedRAWPreview(candidate: small, requiredSize: 120) {
            decodes += 1
            return full
        }
        #expect(upgraded?.width == 120)
        #expect(decodes == 1)
        let sufficient = FullScreenImageCache.resolvedRAWPreview(candidate: full, requiredSize: 120) {
            decodes += 1
            return nil
        }
        #expect(sufficient?.width == 120)
        #expect(decodes == 1)
        #expect(FullScreenImageCache.resolvedRAWPreview(candidate: small, requiredSize: 120) { nil } == nil)
        #expect(FullScreenImageCache.resolvedRAWPreview(candidate: nil, requiredSize: 120) { small } == nil)
        #expect(FullScreenImageCache.resolvedRAWPreview(candidate: nil, requiredSize: 120) { full }?.width == 120)
    }

    @Test("RAW fallback drops pixels when cancelled during decoding")
    func cancelledRAWFallback() async throws {
        let url = try makeTempPNG()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let full = try #require(FullScreenImageCache.loadFullResolution(from: url))
        let result = await Task {
            FullScreenImageCache.resolvedRAWPreview(candidate: nil, requiredSize: 64) {
                withUnsafeCurrentTask { $0?.cancel() }
                return full
            }
        }.value
        #expect(result == nil)
    }

    /// Writes a small solid-color PNG to a unique temp file and returns its URL.
    /// Caller is responsible for removing the parent directory.
    private func makeTempPNG(width: Int = 64, height: Int = 64) throws -> URL {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = {
            ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            return ctx.makeImage()
        }() else {
            throw CocoaError(.featureUnsupported)
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fsic-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("sample.png")
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
        return url
    }

    /// Writes a two-image TIFF that ImageIO can decode through the same embedded-preview
    /// API used for RAW files, allowing the async boundary to be tested without a fixture.
    private func makeTempMultiImageTIFF(primaryOrientation: Int = 1) throws -> URL {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        func makeImage(width: Int, height: Int, red: CGFloat) throws -> CGImage {
            guard let context = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { throw CocoaError(.featureUnsupported) }
            context.setFillColor(CGColor(red: red, green: 0.4, blue: 0.6, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            guard let image = context.makeImage() else { throw CocoaError(.featureUnsupported) }
            return image
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fsic-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("sample.tiff")
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.tiff.identifier as CFString, 2, nil
        ) else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(
            destination,
            try makeImage(width: 64, height: 48, red: 0.2),
            [kCGImagePropertyOrientation: primaryOrientation] as CFDictionary
        )
        CGImageDestinationAddImage(destination, try makeImage(width: 32, height: 24, red: 0.8), nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return url
    }

    /// Writes a non-square TIFF with an EXIF orientation tag so the same ImageIO path used by
    /// Pixel Analysis can be checked through all eight display transforms.
    private func makeTempOrientedTIFF(
        width: Int = 120,
        height: Int = 80,
        orientation: Int
    ) throws -> URL {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CocoaError(.featureUnsupported)
        }
        context.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.3, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.9, green: 0.2, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 3, height: height / 2))
        guard let image = context.makeImage() else {
            throw CocoaError(.featureUnsupported)
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fsic-oriented-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let url = directory.appendingPathComponent("orientation-\(orientation).tiff")
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.tiff.identifier as CFString,
            1,
            nil
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImagePropertyOrientation: orientation] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return url
    }

    @Test("Async embedded preview extraction resumes with an image")
    func asyncEmbeddedPreviewExtraction() async throws {
        let url = try makeTempMultiImageTIFF()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        // Match the foreground callers that originally triggered Thread Performance Checker.
        let result = await Task.detached(priority: .userInitiated) {
            await FullScreenImageCache.extractEmbeddedPreviewOffPoolWithOrientation(from: url)
        }.value

        #expect(result != nil)
        #expect(result?.image.width ?? 0 > 0)
        #expect(result?.image.height ?? 0 > 0)
        #expect(result?.orientation == 1)
    }

    @Test("Cancelled embedded extraction returns no pixels through its default-QoS boundary")
    func cancelledEmbeddedPreviewExtraction() async throws {
        let url = try makeTempMultiImageTIFF()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let result = await Task(priority: .userInitiated) {
            withUnsafeCurrentTask { $0?.cancel() }
            return await FullScreenImageCache.extractEmbeddedPreviewOffPoolWithOrientation(from: url)
        }.value
        #expect(result == nil)
    }

    @Test("Embedded preview worker preserves ImageIO's baked orientation and geometry")
    func embeddedPreviewOrientationGeometry() async throws {
        let url = try makeTempMultiImageTIFF(primaryOrientation: 6)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let result = try #require(await FullScreenImageCache.extractEmbeddedPreviewOffPoolWithOrientation(
            from: url
        ))

        #expect(result.orientation == 6)
        #expect(result.image.width == 48)
        #expect(result.image.height == 64)
    }

    @Test("Async preview and full-resolution workers preserve decoded orientation and size")
    func asyncDecodeOrientationGeometry() async throws {
        let url = try makeTempOrientedTIFF(orientation: 6)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let hdrPreview = try #require(await FullScreenImageCache.loadHDRPreviewOffPoolWithOrientation(
            from: url, maxPixelSize: 40
        ))
        let hdrFull = try #require(await FullScreenImageCache.loadHDRFullResolutionOffPoolWithOrientation(from: url))
        let rasterPreview = try #require(await FullScreenImageCache.loadDownsampledOffPoolWithOrientation(
            from: url, maxPixelSize: 40
        ))
        let rasterFull = try #require(await FullScreenImageCache.loadFullResolutionOffPoolWithOrientation(from: url))

        #expect(hdrPreview.orientation == 6)
        #expect(hdrFull.orientation == 6)
        #expect(rasterPreview.orientation == 6)
        #expect(rasterFull.orientation == 6)
        // The 80 × 120 display frame scales to 26⅔ × 40; Core Image reports
        // the enclosing whole-pixel extent of the transformed image.
        #expect(hdrPreview.image.extent.size == CGSize(width: 27, height: 40))
        #expect(hdrFull.image.extent.size == CGSize(width: 80, height: 120))
        #expect(abs(rasterPreview.image.width - 27) <= 1)
        #expect(rasterPreview.image.height == 40)
        #expect(rasterFull.image.width == 80)
        #expect(rasterFull.image.height == 120)
    }

    @Test("Adaptive HDR expansion is limited to gain-map-capable containers")
    func adaptiveHDRExpansionRouting() {
        for ext in ["jpg", "jpeg", "heic", "heif"] {
            #expect(FullScreenImageCache.usesAdaptiveHDRExpansion(
                for: URL(fileURLWithPath: "/tmp/image.\(ext)")
            ))
        }
        for ext in ["tif", "tiff", "jxl", "png", "avif"] {
            #expect(!FullScreenImageCache.usesAdaptiveHDRExpansion(
                for: URL(fileURLWithPath: "/tmp/image.\(ext)")
            ))
        }
    }

    @Test("Final edited previews fit a retina cache shared by two browser panes")
    @MainActor
    func oversizedEditedPreviewFitsTwoPaneBudget() throws {
        let url = try makeTempPNG(width: 4200, height: 2800)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let source = try #require(CIImage(contentsOf: url))
        let sized = FullScreenImageCache.screenSizedPreview(source, maxPixelSize: 3456)
        let rendered = try #require(CameraRawApproximation.createDisplayCGImage(sized, from: sized.extent))
        #expect(max(rendered.width, rendered.height) <= 3457)
        #expect(FullScreenImageCache.hasEnoughPixels(rendered, for: 3456))
        let coordinator = ImageMemoryCoordinator(availableMemory: { 8 * 1_024 * 1_024 * 1_024 }, observesSystemPressure: false)
        let firstPane = FullScreenImageCache(memoryCoordinator: coordinator)
        let secondPane = FullScreenImageCache(memoryCoordinator: coordinator)
        defer { withExtendedLifetime(secondPane) {} }
        firstPane.store(rendered, for: url, orientation: 1, renderToken: "edited", isEdited: true)
        #expect(firstPane.cachedImage(for: url, orientation: 1, renderToken: "edited", isEdited: true, minimumPixelSize: 3456) != nil)
        let small = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 100, height: 60))
        #expect(FullScreenImageCache.screenSizedPreview(small, maxPixelSize: 3456).extent == small.extent)
    }

    @Test("Edited RAW quality retries asynchronously and rejects undersized results")
    func editedRAWQualityRetry() async throws {
        let url = try makeTempPNG(width: 128, height: 64)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let full = try #require(FullScreenImageCache.loadDownsampled(from: url, maxPixelSize: 128))
        let small = try #require(FullScreenImageCache.loadDownsampled(from: url, maxPixelSize: 32))
        let upgraded = await FullScreenImageCache.resolvedRAWPreviewAsync(candidate: small, requiredSize: 128) { full }
        #expect(upgraded?.width == 128)
        #expect(await FullScreenImageCache.resolvedRAWPreviewAsync(candidate: small, requiredSize: 128) { small } == nil)
        let reused = await FullScreenImageCache.resolvedRAWPreviewAsync(candidate: full, requiredSize: 128) {
            Issue.record("A sufficient render must not trigger another sensor decode")
            return nil
        }
        #expect(reused?.width == 128)
    }

    @Test("Navigation preserves a running prefetch for the newly selected image")
    func selectedPrefetchSurvivesNavigation() async throws {
        let url = try makeTempPNG()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let pixels = try #require(FullScreenImageCache.loadDownsampled(from: url, maxPixelSize: 256))
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let cache = FullScreenImageCache(memoryCoordinator: isolatedPrefetchCoordinator(), previewDecoder: { _, _, _, _ in
            entered.continuation.yield(())
            // Model a non-preemptible decode that finishes after navigation.
            for await _ in release.stream { break }
            return pixels
        })
        let placeholder = URL(fileURLWithPath: "/tmp/placeholder-\(UUID().uuidString).jpg")
        cache.startPrefetch(currentIndex: 0, images: [placeholder, url], direction: .forward, screenMaxPx: 256)
        for await _ in entered.stream { break }
        cache.startPrefetch(currentIndex: 1, images: [placeholder, url], direction: .forward, screenMaxPx: 256)
        release.continuation.yield(())
        release.continuation.finish()

        #expect(await cache.awaitPrefetchedImage(for: url) != nil)
        #expect(cache.cachedImage(for: url) != nil)
        cache.cancelAllPrefetch()
        entered.continuation.finish()
    }

    @Test("Returns nil when no prefetch is in flight for the URL")
    func noInFlightPrefetchReturnsNil() async {
        let cache = FullScreenImageCache()
        let url = URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).jpg")
        #expect(await cache.awaitPrefetchedImage(for: url) == nil)
    }

    @Test("Awaits an in-flight prefetch and returns the decoded image")
    func awaitsInFlightPrefetch() async throws {
        let cache = FullScreenImageCache()
        let url = try makeTempPNG()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        // Index 1 with forward direction falls inside the prefetch-ahead window,
        // so startPrefetch registers (and begins) a decode task for `url`.
        let placeholder = URL(fileURLWithPath: "/tmp/placeholder-\(UUID().uuidString).jpg")
        cache.startPrefetch(
            currentIndex: 0,
            images: [placeholder, url],
            direction: .forward,
            screenMaxPx: 256
        )

        let image = await cache.awaitPrefetchedImage(for: url)
        #expect(image != nil)
        // Awaiting the prefetch leaves the image in the cache for instant reuse —
        // the foreground load avoids decoding it a second time.
        #expect(cache.cachedImage(for: url) != nil)
    }

    @Test("Suppressed prefetch is a no-op; un-suppressing restores it")
    func suppressedPrefetchIsNoOp() async throws {
        let cache = FullScreenImageCache()
        let url = try makeTempPNG()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let placeholder = URL(fileURLWithPath: "/tmp/placeholder-\(UUID().uuidString).jpg")

        // While suppressed (as during develop editing), startPrefetch registers no task —
        // so its ImageIO XMP parsing can't race the editor's concurrent NSXML sidecar write.
        cache.setPrefetchSuppressed(true)
        #expect(cache.isPrefetchSuppressed)
        cache.startPrefetch(currentIndex: 0, images: [placeholder, url], direction: .forward, screenMaxPx: 256)
        #expect(await cache.awaitPrefetchedImage(for: url) == nil)
        #expect(cache.cachedImage(for: url) == nil)

        // Un-suppressing (returning to the browser) restores prefetching.
        cache.setPrefetchSuppressed(false)
        #expect(!cache.isPrefetchSuppressed)
        cache.startPrefetch(currentIndex: 0, images: [placeholder, url], direction: .forward, screenMaxPx: 256)
        #expect(await cache.awaitPrefetchedImage(for: url) != nil)
    }

    @Test("Edit-variant mismatch falls through to a fresh decode")
    func mismatchedEditVariantReturnsNil() async throws {
        let cache = FullScreenImageCache()
        let url = try makeTempPNG()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        // Prefetch the unedited variant...
        let placeholder = URL(fileURLWithPath: "/tmp/placeholder-\(UUID().uuidString).jpg")
        cache.startPrefetch(
            currentIndex: 0,
            images: [placeholder, url],
            direction: .forward,
            screenMaxPx: 256,
            isEdited: false
        )

        // ...but ask for the edited variant: the in-flight task is awaited, yet the
        // edited cache stays empty, so the caller is told to decode itself.
        #expect(await cache.awaitPrefetchedImage(for: url, isEdited: true) == nil)
    }

    @Test("Orientation variants for the same URL prefetch independently")
    func orientationVariantsPrefetchIndependently() async throws {
        let cache = FullScreenImageCache()
        let url = try makeTempPNG()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let placeholder = URL(fileURLWithPath: "/tmp/placeholder-\(UUID().uuidString).jpg")

        cache.startPrefetch(
            currentIndex: 0,
            images: [placeholder, url],
            direction: .forward,
            screenMaxPx: 256,
            orientationForURL: { _ in 1 }
        )
        cache.startPrefetch(
            currentIndex: 0,
            images: [placeholder, url],
            direction: .forward,
            screenMaxPx: 256,
            orientationForURL: { _ in 3 }
        )

        #expect(await cache.awaitPrefetchedImage(for: url, orientation: 1) != nil)
        #expect(await cache.awaitPrefetchedImage(for: url, orientation: 3) != nil)
        #expect(cache.cachedImage(for: url, orientation: 1) != nil)
        #expect(cache.cachedImage(for: url, orientation: 3) != nil)
    }

    @Test("Cropped previews preserve the requested output resolution")
    func croppedPreviewPreservesOutputResolution() async throws {
        let url = try makeTempPNG(width: 1024, height: 512)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        var settings = CameraRawSettings()
        // This crop's longest edge is half the source's longest edge. A 256 px full-frame
        // decode would therefore leave a 128 px crop; the crop-aware path decodes at 512 px.
        settings.crop = CameraRawCrop(
            top: 0,
            left: 0.375,
            bottom: 1,
            right: 0.625,
            angle: 0,
            hasCrop: true
        )

        let image = await FullScreenImageCache.decodedEditedPreview(
            for: url,
            settings: settings,
            orientation: 1,
            screenMaxPx: 256
        )

        let result = try #require(image)
        #expect(max(result.width, result.height) >= 250)
    }

    @Test("Analysis preview decode bakes all EXIF orientations into display geometry")
    func analysisPreviewOrientationGeometry() throws {
        for orientation in 1...8 {
            let url = try makeTempOrientedTIFF(orientation: orientation)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

            let decoded = try #require(
                FullScreenImageCache.loadDownsampledWithOrientation(
                    from: url,
                    maxPixelSize: 512
                )
            )
            let expectedSize = orientation >= 5
                ? (width: 80, height: 120)
                : (width: 120, height: 80)

            #expect(decoded.orientation == orientation)
            #expect(decoded.image.width == expectedSize.width)
            #expect(decoded.image.height == expectedSize.height)
        }
    }

    @Test("Cropped analysis previews stay renderable through every EXIF orientation")
    func croppedAnalysisPreviewsAcrossOrientations() async throws {
        var settings = CameraRawSettings()
        settings.crop = CameraRawCrop(
            top: 0.2,
            left: 0.25,
            bottom: 0.8,
            right: 0.75,
            angle: 3,
            hasCrop: true
        )

        for orientation in 1...8 {
            let url = try makeTempOrientedTIFF(orientation: orientation)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

            let preview = try #require(
                await FullScreenImageCache.decodedEditedPreview(
                    for: url,
                    settings: settings,
                    orientation: orientation,
                    screenMaxPx: 256
                )
            )
            #expect(preview.width > 0)
            #expect(preview.height > 0)

            for mode in [
                AnalysisPixelViewMode.red,
                .luminance,
                .alpha,
                .edges,
                .compressionResidual
            ] {
                let derived = try #require(
                    AnalysisPixelViewRenderer.render(preview, mode: mode)
                )
                #expect(derived.width == preview.width)
                #expect(derived.height == preview.height)
            }
        }
    }

    @Test("Malformed sources fail closed across analysis preview loaders")
    func malformedAnalysisSourceFailsClosed() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fsic-malformed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("broken.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xE1, 0x00, 0x40, 0x01]).write(
            to: url,
            options: .atomic
        )

        #expect(
            FullScreenImageCache.loadDownsampled(
                from: url,
                maxPixelSize: 256
            ) == nil
        )
        #expect(
            FullScreenImageCache.loadHDRPreview(
                from: url,
                maxPixelSize: 256
            ) == nil
        )
        #expect(
            await FullScreenImageCache.decodedEditedPreview(
                for: url,
                settings: nil,
                orientation: 1,
                screenMaxPx: 256
            ) == nil
        )
    }

    @Test("Thumbnail service source-decodes cropped non-RAW images")
    func thumbnailServiceSourceDecodesCroppedNonRAW() async throws {
        let url = try makeTempPNG(width: 1024, height: 512)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        var settings = CameraRawSettings()
        settings.crop = CameraRawCrop(
            top: 0,
            left: 0.375,
            bottom: 1,
            right: 0.625,
            angle: 0,
            hasCrop: true
        )

        let thumbnail = await ThumbnailService().renderEditedThumbnail(
            for: url,
            settings: settings,
            exifOrientation: 1
        )
        let result = try #require(thumbnail?.cgImage(
            forProposedRect: nil,
            context: nil,
            hints: nil
        ))
        #expect(max(result.width, result.height) >= 470)
    }

    @Test("Crop-aware decode sizing handles rotated source axes and caps at native size")
    func cropAwareDecodeSizing() {
        var settings = CameraRawSettings()
        settings.crop = CameraRawCrop(
            top: 0.25,
            left: 0.4,
            bottom: 0.75,
            right: 0.6,
            angle: 0,
            hasCrop: true
        )

        let upright = FullScreenImageCache.cropAwareSourceMaxPixelSize(
            outputMaxPixelSize: 480,
            settings: settings,
            exifOrientation: 1,
            sourcePixelSize: CGSize(width: 6000, height: 4000)
        )
        let rotated = FullScreenImageCache.cropAwareSourceMaxPixelSize(
            outputMaxPixelSize: 480,
            settings: settings,
            exifOrientation: 6,
            sourcePixelSize: CGSize(width: 6000, height: 4000)
        )
        #expect(abs(upright - 1440) < 0.01)
        #expect(abs(rotated - upright) < 0.01)

        settings.crop = CameraRawCrop(
            top: 0.499,
            left: 0.499,
            bottom: 0.501,
            right: 0.501,
            angle: 0,
            hasCrop: true
        )
        let capped = FullScreenImageCache.cropAwareSourceMaxPixelSize(
            outputMaxPixelSize: 480,
            settings: settings,
            exifOrientation: 1,
            sourcePixelSize: CGSize(width: 6000, height: 4000)
        )
        #expect(capped == 6000)
    }

    @Test("Invalidating one URL preserves another URL's edited variants")
    func editedInvalidationIsScopedToURL() throws {
        let cache = FullScreenImageCache()
        let firstURL = URL(fileURLWithPath: "/tmp/first-\(UUID().uuidString).jpg")
        let secondURL = URL(fileURLWithPath: "/tmp/second-\(UUID().uuidString).jpg")
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: 8, height: 8,
            bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = context.makeImage() else {
            throw CocoaError(.featureUnsupported)
        }

        cache.store(image, for: firstURL, orientation: 1, renderToken: "first", isEdited: true)
        cache.store(image, for: secondURL, orientation: 3, renderToken: "second", isEdited: true)
        cache.storeDisplayPreview(image, for: firstURL, orientation: 1, renderToken: "first", isEdited: true)
        cache.storeDisplayPreview(image, for: secondURL, orientation: 3, renderToken: "second", isEdited: true)

        cache.invalidateEditedImage(for: firstURL)

        #expect(cache.cachedImage(for: firstURL, orientation: 1, renderToken: "first", isEdited: true) == nil)
        #expect(cache.cachedDisplayPreview(for: firstURL, orientation: 1, renderToken: "first", isEdited: true) == nil)
        #expect(cache.cachedImage(for: secondURL, orientation: 3, renderToken: "second", isEdited: true) != nil)
        #expect(cache.cachedDisplayPreview(for: secondURL, orientation: 3, renderToken: "second", isEdited: true) != nil)
    }

    @Test("PSD and PSB files are view-only viewable images that decode without inheriting sibling XMP")
    func psdAndPsbDecodeAndIgnoreSiblingXMP() async throws {
        func makeMinimalPhotoshopData(width: UInt32, height: UInt32, version: UInt16) -> Data {
            var data = Data()
            func appendBE16(_ v: UInt16) { var be = v.bigEndian; data.append(Data(bytes: &be, count: 2)) }
            func appendBE32(_ v: UInt32) { var be = v.bigEndian; data.append(Data(bytes: &be, count: 4)) }
            func appendBE64(_ v: UInt64) { var be = v.bigEndian; data.append(Data(bytes: &be, count: 8)) }

            data.append(contentsOf: "8BPS".utf8)
            appendBE16(version)
            data.append(Data(count: 6))
            appendBE16(3)
            appendBE32(height)
            appendBE32(width)
            appendBE16(8)
            appendBE16(3)
            appendBE32(0)
            appendBE32(0)
            if version == 2 { appendBE64(0) } else { appendBE32(0) }
            appendBE16(0)
            let count = Int(width * height)
            data.append(Data(repeating: 200, count: count))
            data.append(Data(repeating: 120, count: count))
            data.append(Data(repeating: 60, count: count))
            return data
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let psdURL = dir.appendingPathComponent("composite.psd")
        let psbURL = dir.appendingPathComponent("large.psb")
        let videoURL = dir.appendingPathComponent("clip.mov")
        let sidecarURL = dir.appendingPathComponent("composite.xmp")

        try makeMinimalPhotoshopData(width: 240, height: 160, version: 1).write(to: psdURL)
        try makeMinimalPhotoshopData(width: 180, height: 120, version: 2).write(to: psbURL)
        try Data().write(to: videoURL)
        let xmp = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:tiff="http://ns.adobe.com/tiff/1.0/"
                             xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
                             tiff:Orientation="6"
                             crs:Exposure2012="+1.50"/>
          </rdf:RDF>
        </x:xmpmeta>
        """
        try Data(xmp.utf8).write(to: sidecarURL)

        #expect(!SupportedImageFormats.isSupported(url: psdURL))
        #expect(SupportedImageFormats.isViewOnlyImage(url: psdURL))
        #expect(SupportedImageFormats.isViewableImage(url: psdURL))
        #expect(!SupportedImageFormats.isSupported(url: psbURL))
        #expect(SupportedImageFormats.isViewOnlyImage(url: psbURL))
        #expect(SupportedImageFormats.isViewableImage(url: psbURL))
        #expect(!SupportedImageFormats.isViewableImage(url: videoURL))

        // Presentation facts read PSD dimensions without picking up sibling XMP edits/rotation.
        let factsResult = await FullScreenImagePresentationFactsService().load(
            imageURL: psdURL,
            requestID: UUID()
        )
        guard case .loaded(let facts) = factsResult else {
            Issue.record("Expected presentation facts to load for PSD")
            return
        }
        #expect(facts.pixelWidth == 240)
        #expect(facts.pixelHeight == 160)
        #expect(facts.sidecarCameraRaw == nil)
        #expect(facts.sidecarOrientation == nil)

        // Downsampled and full-res decodes succeed for both PSD and PSB.
        let downsampledPSD = try #require(FullScreenImageCache.loadDownsampledWithOrientation(from: psdURL, maxPixelSize: 120))
        #expect(downsampledPSD.image.width == 120)
        #expect(downsampledPSD.image.height == 80)

        let fullPSB = try #require(FullScreenImageCache.loadFullResolutionWithOrientation(from: psbURL))
        #expect(fullPSB.image.width == 180)
        #expect(fullPSB.image.height == 120)

        // Prefetch skips videos and caches PSD in the unedited slot even when edited mode is active.
        let cache = FullScreenImageCache()
        let placeholder = URL(fileURLWithPath: "/tmp/placeholder-\(UUID().uuidString).jpg")
        cache.startPrefetch(
            currentIndex: 0,
            images: [placeholder, videoURL, psdURL],
            direction: .forward,
            screenMaxPx: 256,
            isEdited: true,
            orientationForURL: { _ in 1 }
        )

        #expect(await cache.awaitPrefetchedImage(for: videoURL, orientation: 1, isEdited: false) == nil)
        let prefetchedPSD = await cache.awaitPrefetchedImage(for: psdURL, orientation: 1, isEdited: false)
        #expect(prefetchedPSD?.width == 240)
        #expect(prefetchedPSD?.height == 160)
        #expect(cache.cachedImage(for: psdURL, orientation: 1, renderToken: "none", isEdited: true) == nil)
    }

    @Test("Tracked pre-cache hands off in-flight decode to awaitPrefetchedImage and normalizes native HDR tokens")
    func trackedPreCacheHandoffAndHDRNormalization() async throws {
        var rawSettings = CameraRawSettings()
        rawSettings.exposure2012 = 0.5
        let normalized = FullScreenImageCache.hdrNormalized(rawSettings, isNativeHDR: true)
        #expect(normalized?.hdrEditMode == 1)
        let sdrUnchanged = FullScreenImageCache.hdrNormalized(rawSettings, isNativeHDR: false)
        #expect(sdrUnchanged?.hdrEditMode == nil)

        let url = try makeTempPNG()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let pixels = try #require(FullScreenImageCache.loadDownsampled(from: url, maxPixelSize: 256))
        let cache = FullScreenImageCache(memoryCoordinator: isolatedPrefetchCoordinator())
        let token = FullScreenImageCache.renderToken(settings: normalized, isEdited: true)

        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let preCacheTask = Task {
            await cache.runTrackedPreCache(
                for: url,
                orientation: 1,
                renderToken: token,
                isEdited: true
            ) {
                started.continuation.yield(())
                for await _ in release.stream { break }
                return pixels
            }
        }
        for await _ in started.stream { break }

        let consumer = Task {
            await cache.awaitPrefetchedImage(
                for: url,
                orientation: 1,
                renderToken: token,
                isEdited: true
            )
        }
        await Task.yield()
        release.continuation.yield(())

        let joined = await consumer.value
        let preCached = await preCacheTask.value
        #expect(joined != nil)
        #expect(preCached != nil)
        #expect(joined === pixels)
    }

    @Test("Invalidating an image while runTrackedPreCache is in flight revokes stale publication")
    func trackedPreCacheRespectsInFlightInvalidation() async throws {
        let url = try makeTempPNG()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let pixels = try #require(FullScreenImageCache.loadDownsampled(from: url, maxPixelSize: 256))
        let cache = FullScreenImageCache(memoryCoordinator: isolatedPrefetchCoordinator())

        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let preCacheTask = Task {
            await cache.runTrackedPreCache(
                for: url,
                orientation: 1,
                renderToken: "edited-v1",
                isEdited: true
            ) {
                started.continuation.yield(())
                for await _ in release.stream { break }
                return pixels
            }
        }
        for await _ in started.stream { break }

        cache.invalidateImage(for: url)
        release.continuation.yield(())

        let result = await preCacheTask.value
        #expect(result == nil)
        #expect(cache.cachedImage(for: url, orientation: 1, renderToken: "edited-v1", isEdited: true) == nil)
    }

    @Test("prioritizeForegroundNavigation cancels stale prefetches while preserving an active target prefetch")
    func prioritizeForegroundNavigationCancelsOthersAndKeepsTarget() async throws {
        let targetURL = try makeTempPNG()
        let staleURL = try makeTempPNG()
        defer {
            try? FileManager.default.removeItem(at: targetURL.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: staleURL.deletingLastPathComponent())
        }
        let pixels = try #require(FullScreenImageCache.loadDownsampled(from: targetURL, maxPixelSize: 256))
        let targetEntered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let cache = FullScreenImageCache(
            memoryCoordinator: isolatedPrefetchCoordinator(),
            previewDecoder: { url, _, _, _ in
                if url == targetURL {
                    targetEntered.continuation.yield(())
                }
                for await _ in release.stream { break }
                return pixels
            },
            prefetchRenderWorker: EditedPreviewRenderWorker()
        )
        let placeholder = URL(fileURLWithPath: "/tmp/placeholder-\(UUID().uuidString).jpg")
        cache.startPrefetch(
            currentIndex: 0,
            images: [placeholder, targetURL, staleURL],
            direction: .forward,
            screenMaxPx: 256
        )
        for await _ in targetEntered.stream { break }

        cache.prioritizeForegroundNavigation(to: targetURL)
        release.continuation.yield(())
        release.continuation.finish()

        #expect(await cache.awaitPrefetchedImage(for: targetURL) != nil)
        #expect(cache.cachedImage(for: staleURL) == nil)
        targetEntered.continuation.finish()
    }

    @Test("prioritizeForegroundNavigation drops queued target prefetch when shared worker is occupied by a different URL")
    func prioritizeForegroundNavigationDropsQueuedTargetBehindOccupiedWorker() async throws {
        let occupiedURL = try makeTempPNG()
        let targetURL = try makeTempPNG()
        defer {
            try? FileManager.default.removeItem(at: occupiedURL.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: targetURL.deletingLastPathComponent())
        }
        let pixels = try #require(FullScreenImageCache.loadDownsampled(from: targetURL, maxPixelSize: 256))
        let worker = EditedPreviewRenderWorker()
        let releaseOccupied = AsyncStream<Void>.makeStream()
        let targetEntered = AsyncStream<Void>.makeStream()
        let cache = FullScreenImageCache(
            memoryCoordinator: isolatedPrefetchCoordinator(),
            previewDecoder: { url, _, _, _ in
                if url == targetURL {
                    targetEntered.continuation.yield(())
                    for await _ in releaseOccupied.stream { break }
                }
                return pixels
            },
            prefetchRenderWorker: worker
        )
        let placeholder = URL(fileURLWithPath: "/tmp/placeholder-\(UUID().uuidString).jpg")
        // Simulate an active non-preemptible RAW decode on the shared worker for another photo.
        let occupiedToken = worker.beginDecode(for: occupiedURL)
        defer { worker.endDecode(occupiedToken) }
        #expect(worker.isOccupiedByDifferentURL(than: targetURL))
        #expect(!worker.isOccupiedByDifferentURL(than: occupiedURL))

        cache.startPrefetch(
            currentIndex: 0,
            images: [placeholder, targetURL],
            direction: .forward,
            screenMaxPx: 256
        )
        for await _ in targetEntered.stream { break }

        // Navigating to targetURL while another URL occupies the shared serial worker drops the
        // queued target prefetch so foreground decode starts immediately instead of stalling.
        cache.prioritizeForegroundNavigation(to: targetURL)
        #expect(await cache.awaitPrefetchedImage(for: targetURL) == nil)

        releaseOccupied.continuation.yield(())
        releaseOccupied.continuation.finish()
        targetEntered.continuation.finish()
    }

    @Test("awaitPrefetchedImage returns promptly on caller cancellation without cancelling the shared prefetch")
    func awaitPrefetchedImageHonorsCallerCancellation() async throws {
        let url = try makeTempPNG()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let pixels = try #require(FullScreenImageCache.loadDownsampled(from: url, maxPixelSize: 256))
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let cache = FullScreenImageCache(
            memoryCoordinator: isolatedPrefetchCoordinator(),
            previewDecoder: { _, _, _, _ in
                entered.continuation.yield(())
                for await _ in release.stream { break }
                return pixels
            }
        )
        let placeholder = URL(fileURLWithPath: "/tmp/placeholder-\(UUID().uuidString).jpg")
        cache.startPrefetch(
            currentIndex: 0,
            images: [placeholder, url],
            direction: .forward,
            screenMaxPx: 256
        )
        for await _ in entered.stream { break }

        let cancelledCaller = Task {
            await cache.awaitPrefetchedImage(for: url)
        }
        let liveCaller = Task {
            await cache.awaitPrefetchedImage(for: url)
        }
        await Task.yield()
        cancelledCaller.cancel()

        // The cancelled caller must wake up immediately while the prefetch is still blocked.
        #expect(await cancelledCaller.value == nil)

        // Releasing the prefetch still delivers the decoded image to the live caller.
        release.continuation.yield(())
        release.continuation.finish()
        #expect(await liveCaller.value != nil)
        entered.continuation.finish()
    }

    @Test("FullScreenForegroundDecodeGate bounds concurrent decodes and hands permits newest-first")
    func foregroundDecodeGateBoundsAndPrioritizesNewest() async {
        let gate = FullScreenForegroundDecodeGate(limit: 2)
        #expect(await gate.acquire())
        #expect(await gate.acquire())

        let cancelledIntermediate = Task { await gate.acquire() }
        let earlierLive = Task { await gate.acquire() }
        while await gate.pendingWaiterCount < 2 {
            await Task.yield()
        }
        let newestLive = Task { await gate.acquire() }
        while await gate.pendingWaiterCount < 3 {
            await Task.yield()
        }

        cancelledIntermediate.cancel()
        #expect(await cancelledIntermediate.value == false)

        // Release one slot: the newest navigation target receives it ahead of older waiters.
        await gate.release()
        #expect(await newestLive.value == true)

        await gate.release()
        #expect(await earlierLive.value == true)

        await gate.release()
        await gate.release()
    }
}

@Suite("ThumbnailDecodeGate")
struct ThumbnailDecodeGateTests {
    @Test("Canceled waiters do not receive permits")
    func canceledWaiterDoesNotReceivePermit() async {
        let gate = ThumbnailDecodeGate(limit: 1)
        let firstPermit = await gate.acquire()
        #expect(firstPermit)

        let waiter = Task {
            await gate.acquire()
        }
        await Task.yield()
        waiter.cancel()

        let canceledPermit = await waiter.value
        #expect(!canceledPermit)

        await gate.release()
        let nextPermit = await gate.acquire()
        #expect(nextPermit)
        await gate.release()
    }

    @Test("Release skips canceled waiters and hands off to the next live waiter")
    func releaseSkipsCanceledWaiter() async {
        let gate = ThumbnailDecodeGate(limit: 1)
        let firstPermit = await gate.acquire()
        #expect(firstPermit)

        let canceledWaiter = Task {
            await gate.acquire()
        }
        let liveWaiter = Task {
            await gate.acquire()
        }
        await Task.yield()
        canceledWaiter.cancel()

        let canceledPermit = await canceledWaiter.value
        #expect(!canceledPermit)

        await gate.release()
        let livePermit = await liveWaiter.value
        #expect(livePermit)
        await gate.release()
    }

    @Test("Visible cell requests acquire permits ahead of queued prefetch requests")
    func visibleWaiterPreemptsPrefetchWaiter() async {
        let gate = ThumbnailDecodeGate(limit: 1)
        #expect(await gate.acquire(priority: .visible))

        let order = OSAllocatedUnfairLock(initialState: [String]())
        let prefetchWaiter = Task {
            let acquired = await gate.acquire(priority: .prefetch)
            if acquired {
                order.withLock { $0.append("prefetch") }
                await gate.release()
            }
        }
        while await gate.pendingWaiterCount < 1 {
            await Task.yield()
        }

        let visibleWaiter = Task {
            let acquired = await gate.acquire(priority: .visible)
            if acquired {
                order.withLock { $0.append("visible") }
                await gate.release()
            }
        }
        while await gate.pendingWaiterCount < 2 {
            await Task.yield()
        }

        await gate.release()
        await visibleWaiter.value
        await prefetchWaiter.value
        #expect(order.withLock { $0 } == ["visible", "prefetch"])
    }
}

@Suite("Full-screen video playback")
struct FullScreenVideoPlaybackTests {
    @Test("Time formatter formats sub-minute, minute, hour, and invalid durations")
    func timeFormatter() {
        #expect(FullScreenVideoTimeFormatter.format(-5) == "0:00")
        #expect(FullScreenVideoTimeFormatter.format(.nan) == "0:00")
        #expect(FullScreenVideoTimeFormatter.format(.infinity) == "0:00")
        #expect(FullScreenVideoTimeFormatter.format(0) == "0:00")
        #expect(FullScreenVideoTimeFormatter.format(9.8) == "0:09")
        #expect(FullScreenVideoTimeFormatter.format(65.2) == "1:05")
        #expect(FullScreenVideoTimeFormatter.format(3_661) == "1:01:01")
    }

    @Test("AVFoundation controller loads, plays, pauses, mutes, seeks, and stops a valid video")
    @MainActor
    func controllerLoadsAndControlsVideo() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let videoURL = dir.appendingPathComponent("clip.mov")
        try await Self.writeMinimalVideo(to: videoURL)

        let controller = FullScreenVideoPlaybackController()
        controller.load(url: videoURL)

        // Wait for async AVURLAsset inspection to complete.
        for _ in 0..<100 where controller.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(!controller.isLoading)
        #expect(controller.loadErrorMessage == nil)
        #expect(controller.loadedURL == videoURL)
        #expect(controller.duration > 0.4)
        #expect(controller.isPlaying)

        controller.togglePlayPause()
        #expect(!controller.isPlaying)

        controller.toggleMute()
        #expect(controller.isMuted)
        #expect(controller.player.isMuted)

        controller.seek(by: 0.2)
        #expect(controller.position >= 0.19)

        controller.stop()
        #expect(controller.loadedURL == nil)
        #expect(!controller.isPlaying)
        #expect(controller.duration == 0)
        #expect(controller.player.currentItem == nil)
    }

    @Test("AVFoundation controller surfaces a clean error for unplayable video files")
    @MainActor
    func controllerReportsUnplayableVideo() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let corruptURL = dir.appendingPathComponent("broken.mov")
        try Data("not a valid movie".utf8).write(to: corruptURL)

        let controller = FullScreenVideoPlaybackController()
        controller.load(url: corruptURL)

        for _ in 0..<100 where controller.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(!controller.isLoading)
        #expect(!controller.isPlaying)
        #expect(controller.duration == 0)
        #expect(controller.loadErrorMessage != nil)
        controller.stop()
    }

    private static func writeMinimalVideo(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 64,
            ]
        )
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let pool = try #require(adaptor.pixelBufferPool)
        for frame in 0..<15 {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(5))
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            let pixelBuffer = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                memset(base, Int32((frame * 17) % 255), CVPixelBufferGetBytesPerRow(pixelBuffer) * 64)
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            adaptor.append(pixelBuffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status == .failed, let error = writer.error {
            throw error
        }
    }
}

@Suite("Full-screen zoom full-resolution pair cache")
struct FullScreenZoomFullResCacheTests {
    private static func makeSolidCGImage(width: Int = 64, height: Int = 48, red: CGFloat = 0.3) throws -> CGImage {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CocoaError(.featureUnsupported)
        }
        ctx.setFillColor(CGColor(red: red, green: 0.4, blue: 0.6, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = ctx.makeImage() else {
            throw CocoaError(.featureUnsupported)
        }
        return image
    }

    @Test("Caches both original and edited hi-res variants simultaneously and replaces on URL change")
    func cachesPairAndReplacesOnNewURL() throws {
        let cache = FullScreenImageCache(memoryCoordinator: isolatedPrefetchCoordinator())
        let urlA = URL(fileURLWithPath: "/virtual/zoom-photo-a.cr3")
        let urlB = URL(fileURLWithPath: "/virtual/zoom-photo-b.cr3")
        let origA = try Self.makeSolidCGImage(width: 80, height: 60, red: 0.1)
        let editA = try Self.makeSolidCGImage(width: 80, height: 60, red: 0.9)
        let origB = try Self.makeSolidCGImage(width: 90, height: 60, red: 0.5)

        cache.storeFullRes(origA, for: urlA, orientation: 1, renderToken: nil, isEdited: false)
        cache.storeFullRes(editA, for: urlA, orientation: 1, renderToken: "tok-1", isEdited: true)

        #expect(cache.cachedFullResImage(for: urlA, orientation: 1, renderToken: nil, isEdited: false) === origA)
        #expect(cache.cachedFullResImage(for: urlA, orientation: 1, renderToken: "tok-1", isEdited: true) === editA)
        // Wrong orientation or render token misses cleanly.
        #expect(cache.cachedFullResImage(for: urlA, orientation: 6, renderToken: nil, isEdited: false) == nil)
        #expect(cache.cachedFullResImage(for: urlA, orientation: 1, renderToken: "tok-2", isEdited: true) == nil)

        // Storing full-res for a new photo drops the previous photo's pair automatically.
        cache.storeFullRes(origB, for: urlB, orientation: 1, renderToken: nil, isEdited: false)
        #expect(cache.cachedFullResImage(for: urlA, orientation: 1, renderToken: nil, isEdited: false) == nil)
        #expect(cache.cachedFullResImage(for: urlA, orientation: 1, renderToken: "tok-1", isEdited: true) == nil)
        #expect(cache.cachedFullResImage(for: urlB, orientation: 1, renderToken: nil, isEdited: false) === origB)
    }

    @Test("Caches original, edited, and crop-only hi-res variants simultaneously for one photo")
    func cachesOriginalEditedAndCropOnlySimultaneously() throws {
        let cache = FullScreenImageCache(memoryCoordinator: isolatedPrefetchCoordinator())
        let url = URL(fileURLWithPath: "/virtual/zoom-triple.cr3")
        let original = try Self.makeSolidCGImage(width: 100, height: 80, red: 0.1)
        let edited = try Self.makeSolidCGImage(width: 60, height: 50, red: 0.9)
        let cropOnly = try Self.makeSolidCGImage(width: 60, height: 50, red: 0.4)

        cache.storeFullRes(original, for: url, orientation: 1, renderToken: nil, isEdited: false)
        cache.storeFullRes(edited, for: url, orientation: 1, renderToken: "tok-edited", isEdited: true)
        cache.storeFullRes(cropOnly, for: url, orientation: 1, renderToken: "tok-crop-only", isEdited: true)

        // All three variants remain resident so holding D (crop-only) or M/E (original) never evicts edited.
        #expect(cache.cachedFullResImage(for: url, orientation: 1, renderToken: nil, isEdited: false) === original)
        #expect(cache.cachedFullResImage(for: url, orientation: 1, renderToken: "tok-edited", isEdited: true) === edited)
        #expect(cache.cachedFullResImage(for: url, orientation: 1, renderToken: "tok-crop-only", isEdited: true) === cropOnly)

        // Invalidating edits drops both edited variants while preserving the original.
        cache.invalidateEditedImage(for: url)
        #expect(cache.cachedFullResImage(for: url, orientation: 1, renderToken: nil, isEdited: false) === original)
        #expect(cache.cachedFullResImage(for: url, orientation: 1, renderToken: "tok-edited", isEdited: true) == nil)
        #expect(cache.cachedFullResImage(for: url, orientation: 1, renderToken: "tok-crop-only", isEdited: true) == nil)
    }

    @Test("Foreground load joins an in-flight counterpart warm and survives waiter cancellation")
    func foregroundCoalescesWithWarmAndSurvivesWaiterCancellation() async throws {
        let cache = FullScreenImageCache(memoryCoordinator: isolatedPrefetchCoordinator())
        let url = URL(fileURLWithPath: "/virtual/zoom-coalesce.cr3")
        let original = try Self.makeSolidCGImage(width: 120, height: 80, red: 0.2)
        let decodeCount = OSAllocatedUnfairLock(initialState: 0)
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()

        // Start speculative counterpart warm.
        cache.warmFullResImage(for: url, orientation: 1, renderToken: nil, isEdited: false) {
            decodeCount.withLock { $0 += 1 }
            entered.continuation.yield(())
            for await _ in release.stream { break }
            return original
        }
        for await _ in entered.stream { break }
        #expect(cache.hasInFlightFullResTask(for: url, orientation: 1, renderToken: nil, isEdited: false))

        // Cancelling neighbour prefetch (as E / hold D does) must NOT kill the active photo's warm.
        cache.cancelAllPrefetch()
        #expect(cache.hasInFlightFullResTask(for: url, orientation: 1, renderToken: nil, isEdited: false))

        // A foreground waiter that cancels early (e.g. user released D quickly) must not cancel the decode.
        let fleetingWaiter = Task {
            await cache.loadOrAwaitFullResImage(for: url, orientation: 1, renderToken: nil, isEdited: false) {
                decodeCount.withLock { $0 += 1 }
                return original
            }
        }
        await Task.yield()
        fleetingWaiter.cancel()
        _ = await fleetingWaiter.value

        // A second foreground load joins the exact same in-flight task without starting a second decode.
        let joinedWaiter = Task {
            await cache.loadOrAwaitFullResImage(for: url, orientation: 1, renderToken: nil, isEdited: false) {
                decodeCount.withLock { $0 += 1 }
                return original
            }
        }
        release.continuation.yield(())
        release.continuation.finish()

        let result = await joinedWaiter.value
        #expect(result === original)
        #expect(decodeCount.withLock { $0 } == 1)
        #expect(cache.cachedFullResImage(for: url, orientation: 1, renderToken: nil, isEdited: false) === original)
        entered.continuation.finish()
    }

    @Test("Invalidation, edit-only invalidation, and memory pressure clean up full-res pair appropriately")
    func invalidationAndMemoryPressureLifecycle() async throws {
        let coordinator = isolatedPrefetchCoordinator()
        let cache = FullScreenImageCache(memoryCoordinator: coordinator)
        let url = URL(fileURLWithPath: "/virtual/zoom-invalidation.cr3")
        let original = try Self.makeSolidCGImage(width: 64, height: 64, red: 0.2)
        let edited = try Self.makeSolidCGImage(width: 64, height: 64, red: 0.8)

        cache.storeFullRes(original, for: url, orientation: 1, renderToken: nil, isEdited: false)
        cache.storeFullRes(edited, for: url, orientation: 1, renderToken: "tok-a", isEdited: true)

        // Edited-only invalidation drops only edited, preserving original.
        cache.invalidateEditedImage(for: url)
        #expect(cache.cachedFullResImage(for: url, orientation: 1, renderToken: nil, isEdited: false) === original)
        #expect(cache.cachedFullResImage(for: url, orientation: 1, renderToken: "tok-a", isEdited: true) == nil)

        // Warning pressure cancels speculative warms while keeping already-loaded full-res images.
        let entered = AsyncStream<Void>.makeStream()
        let warmCancelled = AsyncStream<Void>.makeStream()
        cache.warmFullResImage(for: url, orientation: 1, renderToken: "tok-b", isEdited: true) {
            entered.continuation.yield(())
            await withTaskCancellationHandler {
                try? await Task.sleep(for: .seconds(30))
            } onCancel: {
                warmCancelled.continuation.yield(())
            }
            return edited
        }
        for await _ in entered.stream { break }
        coordinator.handleMemoryPressure(.warning)
        for await _ in warmCancelled.stream { break }
        #expect(!cache.hasInFlightFullResTask(for: url, orientation: 1, renderToken: "tok-b", isEdited: true))
        #expect(cache.cachedFullResImage(for: url, orientation: 1, renderToken: nil, isEdited: false) === original)

        // Critical pressure evicts the full-res pair completely.
        coordinator.handleMemoryPressure(.critical)
        #expect(cache.cachedFullResImage(for: url, orientation: 1, renderToken: nil, isEdited: false) == nil)

        // Re-populate and verify full URL invalidation clears both variants.
        cache.storeFullRes(original, for: url, orientation: 1, renderToken: nil, isEdited: false)
        cache.storeFullRes(edited, for: url, orientation: 1, renderToken: "tok-b", isEdited: true)
        cache.invalidateImage(for: url)
        #expect(cache.cachedFullResImage(for: url, orientation: 1, renderToken: nil, isEdited: false) == nil)
        #expect(cache.cachedFullResImage(for: url, orientation: 1, renderToken: "tok-b", isEdited: true) == nil)

        entered.continuation.finish()
        warmCancelled.continuation.finish()
    }

    @Test("FullScreenZoomHiResPolicy resolves display dimensions, threshold, and counterpart edit mode")
    func zoomHiResPolicy() {
        var croppedSettings = CameraRawSettings()
        croppedSettings.crop = CameraRawCrop(top: 0.25, left: 0.25, bottom: 0.75, right: 0.75, angle: 0, hasCrop: true)

        let uncropped = FullScreenZoomHiResPolicy.displayPixelSize(
            pixelWidth: 8_000,
            pixelHeight: 6_000,
            fileOrientation: 1,
            displayOrientation: 1,
            cameraRaw: croppedSettings,
            renderEdits: false
        )
        #expect(uncropped == CGSize(width: 8_000, height: 6_000))

        let cropped = FullScreenZoomHiResPolicy.displayPixelSize(
            pixelWidth: 8_000,
            pixelHeight: 6_000,
            fileOrientation: 1,
            displayOrientation: 1,
            cameraRaw: croppedSettings,
            renderEdits: true
        )
        #expect(cropped == CGSize(width: 4_000, height: 3_000))

        // On a 3456px Retina display (1.5x = 5184px), uncropped needs full-res while 50% crop does not.
        #expect(FullScreenZoomHiResPolicy.needsFullResolution(sourcePixelSize: uncropped, screenMaxPx: 3_456))
        #expect(!FullScreenZoomHiResPolicy.needsFullResolution(sourcePixelSize: cropped, screenMaxPx: 3_456))

        // Sidecar-rotated portrait swap adjusts dimensions.
        let rotated = FullScreenZoomHiResPolicy.displayPixelSize(
            pixelWidth: 6_000,
            pixelHeight: 4_000,
            fileOrientation: 1,
            displayOrientation: 6,
            cameraRaw: nil,
            renderEdits: false
        )
        #expect(rotated == CGSize(width: 4_000, height: 6_000))

        // Counterpart warming triggers only for supported photos with edits.
        #expect(FullScreenZoomHiResPolicy.counterpartRenderEdits(
            currentRenderEdits: true, isSupportedPhoto: true, editedCameraRaw: croppedSettings
        ) == false)
        #expect(FullScreenZoomHiResPolicy.counterpartRenderEdits(
            currentRenderEdits: false, isSupportedPhoto: true, editedCameraRaw: croppedSettings
        ) == true)
        #expect(FullScreenZoomHiResPolicy.counterpartRenderEdits(
            currentRenderEdits: true, isSupportedPhoto: true, editedCameraRaw: nil
        ) == nil)
        #expect(FullScreenZoomHiResPolicy.counterpartRenderEdits(
            currentRenderEdits: true, isSupportedPhoto: false, editedCameraRaw: croppedSettings
        ) == nil)

        // Multi-mode counterpart warming warms crop-only + original only when develop + crop both exist.
        var editedAndCropped = croppedSettings
        editedAndCropped.exposure2012 = 1.0
        #expect(FullScreenZoomHiResPolicy.counterpartEditModes(
            currentMode: .edited, isSupportedPhoto: true, rawEditedSettings: editedAndCropped, isNativeHDR: false
        ) == [.cropOnly, .original])
        #expect(FullScreenZoomHiResPolicy.counterpartEditModes(
            currentMode: .cropOnly, isSupportedPhoto: true, rawEditedSettings: editedAndCropped, isNativeHDR: false
        ) == [.edited, .original])
        #expect(FullScreenZoomHiResPolicy.counterpartEditModes(
            currentMode: .original, isSupportedPhoto: true, rawEditedSettings: editedAndCropped, isNativeHDR: false
        ) == [.edited, .cropOnly])

        // Crop-only or develop-only photos skip redundant cropOnly warming.
        #expect(FullScreenZoomHiResPolicy.counterpartEditModes(
            currentMode: .edited, isSupportedPhoto: true, rawEditedSettings: croppedSettings, isNativeHDR: false
        ) == [.original])
        var developOnly = CameraRawSettings()
        developOnly.exposure2012 = 0.75
        #expect(FullScreenZoomHiResPolicy.counterpartEditModes(
            currentMode: .edited, isSupportedPhoto: true, rawEditedSettings: developOnly, isNativeHDR: false
        ) == [.original])
    }

    @Test("Redaction-safe placeholder is returned directly by loadOrAwaitFullResImage without caching")
    func redactionPlaceholderReturnedWithoutCaching() async throws {
        let cache = FullScreenImageCache(memoryCoordinator: isolatedPrefetchCoordinator())
        let url = URL(fileURLWithPath: "/virtual/redacted-zoom.cr3")
        let placeholder = try Self.makeSolidCGImage(width: 64, height: 64, red: 0.5)
        defer { RedactionPlaceholderTracking.unregister(placeholder) }

        let returned = await cache.loadOrAwaitFullResImage(
            for: url,
            orientation: 1,
            renderToken: "tok-redacted",
            isEdited: true
        ) {
            RedactionPlaceholderTracking.register(placeholder)
            return placeholder
        }

        // Foreground caller must receive the grey placeholder (never nil over unredacted pixels),
        // while the full-res cache continues refusing to retain placeholder bitmaps.
        #expect(returned === placeholder)
        #expect(cache.cachedFullResImage(for: url, orientation: 1, renderToken: "tok-redacted", isEdited: true) == nil)
    }

    @Test("Fast crop-only path matches CameraRawApproximation crop dimensions and respects overlays")
    func fastCropOnlyPathMatchesCropGeometryAndGuardsOverlays() throws {
        var pureCrop = CameraRawSettings()
        pureCrop.version = "17.0"
        pureCrop.processVersion = "15.4"
        pureCrop.hasSettings = true
        pureCrop.crop = CameraRawCrop(top: 0.25, left: 0.1, bottom: 0.75, right: 0.9, angle: 0, hasCrop: true)
        #expect(!pureCrop.hasDevelopToneOrColorAdjustments)
        #expect(pureCrop.isPureGeometryCrop)

        var withExposure = pureCrop
        withExposure.exposure2012 = 0.5
        #expect(withExposure.hasDevelopToneOrColorAdjustments)
        #expect(!withExposure.isPureGeometryCrop)

        var withAnonymizer = pureCrop
        withAnonymizer.anonymizer = .redactDefaults()
        #expect(!withAnonymizer.isPureGeometryCrop)

        let source = try Self.makeSolidCGImage(width: 200, height: 100, red: 0.3)
        let axisCropped = try #require(FullScreenImageCache.fastAxisAlignedCrop(
            source,
            settings: pureCrop,
            displayOrientation: 1
        ))
        #expect(axisCropped.width == 160)
        #expect(axisCropped.height == 50)

        var rotatedCrop = pureCrop
        rotatedCrop.crop?.angle = 5.0
        #expect(FullScreenImageCache.fastAxisAlignedCrop(
            source,
            settings: rotatedCrop,
            displayOrientation: 1
        ) == nil)
        let rotatedResult = try #require(FullScreenImageCache.fastCropImage(
            source,
            settings: rotatedCrop,
            displayOrientation: 1
        ))
        #expect(rotatedResult.width > 0 && rotatedResult.height > 0)
    }

    @Test("Foreground edited preview coalesces across fleeting D/M hold cancellation and cancels on navigation")
    func foregroundEditedPreviewCoalescesAcrossHoldAndCancelsOnNavigation() async throws {
        let cache = FullScreenImageCache(memoryCoordinator: isolatedPrefetchCoordinator())
        let urlA = URL(fileURLWithPath: "/virtual/edited-raw-a.arw")
        let urlB = URL(fileURLWithPath: "/virtual/edited-raw-b.arw")
        let rendered = try Self.makeSolidCGImage(width: 120, height: 80, red: 0.7)
        let decodeCount = OSAllocatedUnfairLock(initialState: 0)
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()

        // First waiter cancels early (simulating user holding D/M mid-render).
        let fleeting = Task {
            await cache.loadOrAwaitForegroundEditedPreview(
                for: urlA,
                orientation: 1,
                renderToken: "tok-a",
                minimumPixelSize: 64
            ) {
                decodeCount.withLock { $0 += 1 }
                entered.continuation.yield(())
                for await _ in release.stream { break }
                return rendered
            }
        }
        for await _ in entered.stream { break }
        fleeting.cancel()
        _ = await fleeting.value

        // Returning from D/M rejoins the exact same in-flight decode instead of restarting.
        let returning = Task {
            await cache.loadOrAwaitForegroundEditedPreview(
                for: urlA,
                orientation: 1,
                renderToken: "tok-a",
                minimumPixelSize: 64
            ) {
                decodeCount.withLock { $0 += 1 }
                return rendered
            }
        }
        release.continuation.yield(())
        release.continuation.finish()

        let result = await returning.value
        #expect(result === rendered)
        #expect(decodeCount.withLock { $0 } == 1)
        #expect(cache.cachedImage(for: urlA, orientation: 1, renderToken: "tok-a", isEdited: true) === rendered)

        // Navigating to a different URL cancels any in-flight foreground edited render for the old URL.
        let navEntered = AsyncStream<Void>.makeStream()
        let navCancelled = AsyncStream<Void>.makeStream()
        let secondTask = Task {
            await cache.loadOrAwaitForegroundEditedPreview(
                for: urlA,
                orientation: 1,
                renderToken: "tok-nav",
                minimumPixelSize: 64
            ) {
                navEntered.continuation.yield(())
                await withTaskCancellationHandler {
                    try? await Task.sleep(for: .seconds(30))
                } onCancel: {
                    navCancelled.continuation.yield(())
                }
                return rendered
            }
        }
        for await _ in navEntered.stream { break }
        cache.prioritizeForegroundNavigation(to: urlB)
        for await _ in navCancelled.stream { break }
        _ = await secondTask.value
        entered.continuation.finish()
        navEntered.continuation.finish()
        navCancelled.continuation.finish()
    }

    @Test("fastAxisAlignedCrop matches CameraRawApproximation.applyCrop on .5 vertical boundaries")
    func fastAxisAlignedCropMatchesApplyCropOnHalfPixelBoundaries() throws {
        let width = 100
        let height = 100
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        // Paint a single 1-pixel horizontal white line at CGImage row y = 20 (y-down).
        let markerRow = 20
        for x in 0..<width {
            let offset = (markerRow * width + x) * 4
            pixels[offset] = 255
            pixels[offset + 1] = 255
            pixels[offset + 2] = 255
            pixels[offset + 3] = 255
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let source = try #require(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))

        // top = 0.125 and bottom = 0.875 land on exact .5 pixel boundaries (12.5 and 87.5).
        var settings = CameraRawSettings()
        settings.crop = CameraRawCrop(top: 0.125, left: 0.125, bottom: 0.875, right: 0.875, angle: 0, hasCrop: true)

        let fastCropped = try #require(FullScreenImageCache.fastAxisAlignedCrop(
            source,
            settings: settings,
            displayOrientation: 1
        ))
        let ciSource = CIImage(cgImage: source)
        let ciCropped = CameraRawApproximation.applyCrop(
            to: ciSource,
            originalExtent: ciSource.extent,
            settings: settings,
            exifOrientation: 1
        )
        let referenceCropped = try #require(CameraRawApproximation.createDisplayCGImage(
            ciCropped,
            from: ciCropped.extent
        ))

        #expect(fastCropped.width == referenceCropped.width)
        #expect(fastCropped.height == referenceCropped.height)

        func brightestRow(in image: CGImage) throws -> Int {
            let w = image.width
            let h = image.height
            var rgba = [UInt8](repeating: 0, count: w * h * 4)
            let ctx = try #require(CGContext(
                data: &rgba,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            var bestRow = -1
            var bestVal = -1
            for y in 0..<h {
                let v = Int(rgba[(y * w + w / 2) * 4])
                if v > bestVal {
                    bestVal = v
                    bestRow = y
                }
            }
            return bestRow
        }

        #expect(try brightestRow(in: fastCropped) == brightestRow(in: referenceCropped))
    }

    @Test("MetalEditPipeline.renderOffscreen preserves exact 1:1 pixel alignment without half-texel shift")
    func metalOffscreenRenderPreservesSinglePixelAlignment() throws {
        let size = 32
        let targetX = 16
        let targetY = 16
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let idx = (targetY * size + targetX) * 4
        pixels[idx] = 255
        pixels[idx + 1] = 255
        pixels[idx + 2] = 255
        pixels[idx + 3] = 255

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let source = try #require(CGImage(
            width: size,
            height: size,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: size * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))

        var settings = CameraRawSettings()
        // Non-identity setting that preserves pure white & black pixels while exercising MetalEditPipeline.
        settings.vibrance = 10

        let renderedCI = try #require(MetalEditPipeline.renderOffscreen(
            source: CIImage(cgImage: source),
            settings: settings,
            exifOrientation: 1
        ))
        let renderedCG = try #require(CameraRawApproximation.createDisplayCGImage(
            renderedCI,
            from: renderedCI.extent
        ))
        #expect(renderedCG.width == size)
        #expect(renderedCG.height == size)

        var rgba = [UInt8](repeating: 0, count: size * size * 4)
        let ctx = try #require(CGContext(
            data: &rgba,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(renderedCG, in: CGRect(x: 0, y: 0, width: size, height: size))

        func redChannel(x: Int, y: Int) -> UInt8 {
            rgba[(y * size + x) * 4]
        }

        // Exact pixel center sampling keeps the impulse at (16, 16) with zero bleed into neighbors.
        #expect(redChannel(x: targetX, y: targetY) > 240)
        #expect(redChannel(x: targetX + 1, y: targetY) < 5)
        #expect(redChannel(x: targetX, y: targetY + 1) < 5)
        #expect(redChannel(x: targetX + 1, y: targetY + 1) < 5)
        #expect(redChannel(x: targetX - 1, y: targetY) < 5)
        #expect(redChannel(x: targetX, y: targetY - 1) < 5)
    }

    @Test("screenSizedPreview translates cropped non-zero origins to exact integer zero-origin bounds")
    func screenSizedPreviewZeroesCroppedOrigin() throws {
        // Non-zero cropped extent whose scaled origin would otherwise be fractional (e.g. 201 * 0.4267 = 85.76).
        let croppedExtent = CGRect(x: 201, y: 151, width: 3000, height: 2000)
        let cropped = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: croppedExtent)

        let scaled = FullScreenImageCache.screenSizedPreview(cropped, maxPixelSize: 1280)
        #expect(scaled.extent.origin == .zero)
        #expect(scaled.extent.width == 1280)
        #expect(scaled.extent.height == 853)

        let cg = try #require(CameraRawApproximation.createDisplayCGImage(scaled, from: scaled.extent))
        #expect(cg.width == 1280)
        #expect(cg.height == 853)
    }

    @Test("JPEG XL HDR full-res and preview decodes use single-pass materialized CGImage and preserve HDR headroom")
    func jpegXLSinglePassDecodePreservesDimensionsAndHDR() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("JXLDecodeTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tiffURL = dir.appendingPathComponent("source.tiff")
        let jxlURL = dir.appendingPathComponent("hdr.jxl")

        // Create a 320x200 16-bit Rec.2020 HLG TIFF with bright highlight pixels (> 1.0 linear).
        let width = 320
        let height = 200
        let hlgSpace = try #require(CGColorSpace(name: CGColorSpace.itur_2100_HLG))
        var pixels = [UInt16](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = 52_000
            pixels[i + 1] = 38_000
            pixels[i + 2] = 20_000
            pixels[i + 3] = 65_535
        }
        let data = Data(bytes: &pixels, count: pixels.count * MemoryLayout<UInt16>.size)
        let provider = try #require(CGDataProvider(data: data as CFData))
        let sourceCG = try #require(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 16,
            bitsPerPixel: 64,
            bytesPerRow: width * 8,
            space: hlgSpace,
            bitmapInfo: CGBitmapInfo(
                rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
            ),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let dest = try #require(CGImageDestinationCreateWithURL(tiffURL as CFURL, "public.tiff" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, sourceCG, nil)
        #expect(CGImageDestinationFinalize(dest))

        try await FFmpegService.encodeJXL(
            input: tiffURL.path,
            output: jxlURL.path,
            quality: 1.0,
            isHDR: true,
            force16Bit: true,
            gamut: .rec2020
        )

        #expect(FullScreenImageCache.isJPEGXL(jxlURL))

        let full = try #require(FullScreenImageCache.loadHDRFullResolutionWithOrientation(from: jxlURL))
        #expect(Int(full.image.extent.width) == width)
        #expect(Int(full.image.extent.height) == height)
        #expect(full.orientation == 1)

        let preview = try #require(
            FullScreenImageCache.loadHDRPreviewWithOrientation(from: jxlURL, maxPixelSize: 160)
        )
        #expect(Int(preview.image.extent.width) == 160)
        #expect(Int(preview.image.extent.height) == 100)
        #expect(preview.orientation == 1)

        // Confirm HDR headroom (> 1.0 in extended linear sRGB) survives the single-pass CGImage path.
        let linearSpace = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let ciContext = CIContext(options: [.workingColorSpace: linearSpace])
        var sample = [Float](repeating: 0, count: 4)
        ciContext.render(
            full.image,
            toBitmap: &sample,
            rowBytes: 16,
            bounds: CGRect(x: width / 2, y: height / 2, width: 1, height: 1),
            format: .RGBAf,
            colorSpace: linearSpace
        )
        #expect(sample[0] > 1.2)
    }

    @Test("Non-standardized prefetch URLs are evicted by invalidateEditedImage")
    func nonStandardizedPrefetchURLEvictedOnInvalidate() async throws {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let bitmap = try #require(rep.cgImage)
        let cache = FullScreenImageCache()
        let unstandardized = URL(fileURLWithPath: "/tmp/nonstandard/../nonstandard/photo.jpg")
        let standardized = unstandardized.standardizedFileURL
        let token = "tok-1"

        _ = await cache.runTrackedPreCache(
            for: unstandardized,
            orientation: 1,
            renderToken: token,
            isEdited: true
        ) { bitmap }

        #expect(cache.cachedImage(for: standardized, orientation: 1, renderToken: token, isEdited: true) != nil)
        cache.invalidateEditedImage(for: standardized)
        #expect(cache.cachedImage(for: standardized, orientation: 1, renderToken: token, isEdited: true) == nil)
    }
}
