import CoreGraphics
import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Develop comparison render coordinator")
struct DevelopComparisonRenderCoordinatorTests {
    @Test("a replacement render rejects a cancelled renderer's late pixels")
    func replacementRenderRejectsLatePixels() async throws {
        let coordinator = DevelopComparisonRenderCoordinator(renderDelay: .zero)
        coordinator.openImageComparison(target: ImageFile(url: URL(fileURLWithPath: "/tmp/right.jpg")))

        coordinator.renderImage {
            // Ignore cancellation deliberately to characterize the request-token boundary.
            try? await Task.sleep(for: .milliseconds(80))
            return renderedSource(token: "stale")
        }
        await Task.yield()
        coordinator.renderImage {
            renderedSource(token: "current")
        }

        try await eventually {
            coordinator.liveSource?.source.representation.renderToken == "current"
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(coordinator.liveSource?.source.representation.renderToken == "current")
        #expect(!coordinator.isRendering)
    }

    @Test("closing Compare cancels work and rejects late failures")
    func closeRejectsLateFailure() async throws {
        let coordinator = DevelopComparisonRenderCoordinator(renderDelay: .zero)
        coordinator.openImageComparison(target: ImageFile(url: URL(fileURLWithPath: "/tmp/right.jpg")))
        coordinator.renderImage {
            try? await Task.sleep(for: .milliseconds(50))
            throw TestError.lateFailure
        }

        await Task.yield()
        coordinator.close()
        try await Task.sleep(for: .milliseconds(80))

        #expect(!coordinator.isActive)
        #expect(!coordinator.isRendering)
        #expect(coordinator.liveSource == nil)
        #expect(coordinator.errorMessage == nil)
    }

    @Test("switching comparison modes clears the previous mode and publishes an atomic version pair")
    func modeSwitchPublishesVersionPair() async throws {
        let coordinator = DevelopComparisonRenderCoordinator(renderDelay: .zero)
        coordinator.openImageComparison(target: ImageFile(url: URL(fileURLWithPath: "/tmp/right.jpg")))
        let versionID = UUID()
        coordinator.openVersionComparison(target: .named(versionID))

        #expect(coordinator.imageTarget == nil)
        #expect(coordinator.versionTarget == .named(versionID))
        #expect(coordinator.liveSource == nil)

        coordinator.renderVersion(target: .named(versionID)) {
            .init(
                live: renderedSource(token: "live"),
                target: renderedSource(token: "named")
            )
        }

        try await eventually {
            coordinator.liveSource != nil && coordinator.versionTargetSource != nil
        }
        #expect(coordinator.liveSource?.source.representation.renderToken == "live")
        #expect(coordinator.versionTargetSource?.source.representation.renderToken == "named")
        #expect(coordinator.errorMessage == nil)
    }

    @Test("multi-select image comparison preserves left pane, navigation URLs, and restore selection until closed")
    func multiSelectImageComparisonMetadataLifecycle() {
        let coordinator = DevelopComparisonRenderCoordinator(renderDelay: .zero)
        let a = ImageFile(url: URL(fileURLWithPath: "/tmp/a.arw"))
        let b = ImageFile(url: URL(fileURLWithPath: "/tmp/b.arw"))
        let c = ImageFile(url: URL(fileURLWithPath: "/tmp/c.arw"))
        let restore = DevelopComparisonRenderCoordinator.SelectionSnapshot(
            ids: [a.url, b.url, c.url],
            active: a.url
        )

        coordinator.openImageComparison(
            left: a,
            target: b,
            navigationImageURLs: [a.url, b.url, c.url],
            restoreSelectionOnClose: restore
        )

        #expect(coordinator.isActive)
        #expect(coordinator.initialLeftImage?.url == a.url)
        #expect(coordinator.imageTarget?.url == b.url)
        #expect(coordinator.navigationImageURLs == [a.url, b.url, c.url])
        #expect(coordinator.restoreSelectionOnClose == restore)

        coordinator.close()
        #expect(!coordinator.isActive)
        #expect(coordinator.initialLeftImage == nil)
        #expect(coordinator.navigationImageURLs == nil)
        #expect(coordinator.restoreSelectionOnClose == nil)
    }

    @Test("interactive renders coalesce rapid drag ticks without starving and deliver the latest frame")
    func interactiveRendersCoalesceWithoutStarving() async throws {
        let coordinator = DevelopComparisonRenderCoordinator(renderDelay: .milliseconds(500))
        coordinator.openImageComparison(target: ImageFile(url: URL(fileURLWithPath: "/tmp/right.jpg")))

        var renderedTokens: [String] = []
        coordinator.renderImageInteractive {
            renderedTokens.append("frame-1")
            try await Task.sleep(for: .milliseconds(25))
            return renderedSource(token: "frame-1")
        }
        // Let frame-1 start before pushing rapid intermediate drag ticks.
        await Task.yield()
        coordinator.renderImageInteractive {
            renderedTokens.append("frame-2-dropped")
            return renderedSource(token: "frame-2-dropped")
        }
        coordinator.renderImageInteractive {
            renderedTokens.append("frame-3-latest")
            return renderedSource(token: "frame-3-latest")
        }

        try await eventually {
            coordinator.liveSource?.source.representation.renderToken == "frame-3-latest"
        }
        #expect(renderedTokens == ["frame-1", "frame-3-latest"])
    }

    @Test("cancelRender rejects late pixels and errors from an in-flight interactive render")
    func cancelRenderRejectsLateInteractiveResults() async throws {
        let coordinator = DevelopComparisonRenderCoordinator(renderDelay: .zero)
        coordinator.openImageComparison(target: ImageFile(url: URL(fileURLWithPath: "/tmp/right.jpg")))

        coordinator.renderImageInteractive {
            try? await Task.sleep(for: .milliseconds(60))
            return renderedSource(token: "stale-interactive")
        }
        await Task.yield()
        coordinator.cancelRender()

        coordinator.renderImageInteractive {
            renderedSource(token: "fresh-interactive")
        }

        try await eventually {
            coordinator.liveSource?.source.representation.renderToken == "fresh-interactive"
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(coordinator.liveSource?.source.representation.renderToken == "fresh-interactive")
        #expect(coordinator.errorMessage == nil)
    }

    @Test("Develop comparison baseline normalizes RAW HDR headroom and native HDR mode identically to Develop")
    func developComparisonBaselineMatchesDevelopPipeline() throws {
        // Unedited SDR RAW still needs a non-nil CameraRawSettings with sourceHasHDRHeadroom
        // so Compare decodes via CIRAWFilter instead of showing the camera embedded JPEG.
        let sdrRaw = ImageFile(url: URL(fileURLWithPath: "/tmp/a.arw"))
        let sdrRawBaseline = try #require(
            ComparisonWorkspaceView.developComparisonBaselineSettings(nil, for: sdrRaw)
        )
        #expect(sdrRawBaseline.sourceHasHDRHeadroom == true)
        #expect(sdrRawBaseline.hdrEditMode == nil)

        // Unedited RAW with "Render RAW as HDR" (isNativeHDR) auto-enables hdrEditMode = 1.
        var hdrRaw = ImageFile(url: URL(fileURLWithPath: "/tmp/b.arw"))
        hdrRaw.isNativeHDR = true
        let hdrRawBaseline = try #require(
            ComparisonWorkspaceView.developComparisonBaselineSettings(nil, for: hdrRaw)
        )
        #expect(hdrRawBaseline.sourceHasHDRHeadroom == true)
        #expect(hdrRawBaseline.hdrEditMode == 1)

        // Explicit hdrEditMode = 0 (user turned HDR off) is respected.
        let explicitSDR = CameraRawSettings(hdrEditMode: 0)
        let explicitSDRBaseline = try #require(
            ComparisonWorkspaceView.developComparisonBaselineSettings(explicitSDR, for: hdrRaw)
        )
        #expect(explicitSDRBaseline.sourceHasHDRHeadroom == true)
        #expect(explicitSDRBaseline.hdrEditMode == 0)

        // Unedited SDR JPEG stays nil; unedited native HDR JPEG/HEIC gets hdrEditMode = 1.
        let sdrJPEG = ImageFile(url: URL(fileURLWithPath: "/tmp/c.jpg"))
        #expect(ComparisonWorkspaceView.developComparisonBaselineSettings(nil, for: sdrJPEG) == nil)

        var hdrHEIC = ImageFile(url: URL(fileURLWithPath: "/tmp/d.heic"))
        hdrHEIC.isNativeHDR = true
        let hdrHEICBaseline = try #require(
            ComparisonWorkspaceView.developComparisonBaselineSettings(nil, for: hdrHEIC)
        )
        #expect(hdrHEICBaseline.sourceHasHDRHeadroom == nil)
        #expect(hdrHEICBaseline.hdrEditMode == 1)
    }

    private enum TestError: Error {
        case lateFailure
    }

    private func renderedSource(token: String) -> ComparisonRenderedSource {
        let url = URL(fileURLWithPath: "/tmp/\(token).jpg")
        let revision = SourceImageRevision(
            canonicalURL: url,
            fileResourceIdentifier: nil,
            filenameAtCreation: url.lastPathComponent,
            byteCount: 4,
            contentModificationDate: Date(timeIntervalSince1970: 10),
            pixelWidth: 1,
            pixelHeight: 1,
            exifOrientation: 1,
            sha256: String(repeating: "a", count: 64),
            hashCompletedAt: Date(timeIntervalSince1970: 11)
        )
        let context = CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return ComparisonRenderedSource(
            source: ComparisonSource(
                revision: revision,
                representation: .liveEdit(renderToken: token)
            ),
            image: context.makeImage()!
        )
    }

    private func eventually(
        timeout: Duration = .seconds(30),
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            guard clock.now < deadline else {
                Issue.record("Timed out waiting for coordinator state")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
