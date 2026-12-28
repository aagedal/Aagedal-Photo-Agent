import CoreImage
import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("AI mask selection coordinator")
struct AIMaskSelectionCoordinatorTests {
    @Test("an image change rejects a cancelled generator's late result")
    func imageChangeRejectsLateGeneration() async throws {
        let firstURL = URL(fileURLWithPath: "/tmp/ai-mask-first.raw")
        let secondURL = URL(fileURLWithPath: "/tmp/ai-mask-second.raw")
        let output = generatedMask(target: .person)
        let coordinator = AIMaskSelectionCoordinator { _, _, _, _, _ in
            // Ignore cancellation deliberately: request identity must still reject this result.
            try? await Task.sleep(for: .milliseconds(80))
            return output
        }
        var callbackCount = 0

        coordinator.beginImageSession(firstURL)
        #expect(coordinator.beginSelection(replacing: nil, resetsTarget: true))
        let didStartGeneration = coordinator.generate(
            from: sourceImage,
            sourcePoint: CGPoint(x: 0.3, y: 0.4),
            sourceOrientation: 1,
            imageURL: firstURL
        ) { _, _ in
            callbackCount += 1
        }
        #expect(didStartGeneration)
        await Task.yield()

        coordinator.beginImageSession(secondURL)
        try await Task.sleep(for: .milliseconds(120))
        #expect(callbackCount == 0)
        #expect(!coordinator.isSelecting)
        #expect(!coordinator.isGenerating)
        #expect(coordinator.errorMessage == nil)
    }

    @Test("generation snapshots target and replacement identity")
    func generationSnapshotsRequest() async throws {
        let imageURL = URL(fileURLWithPath: "/tmp/ai-mask-success.raw")
        let replacementID = UUID()
        let recorder = AIMaskGeneratorRecorder(output: generatedMask(target: .face))
        let coordinator = AIMaskSelectionCoordinator { image, points, orientation, target, size in
            await recorder.generate(image, points, orientation, target, size)
        }
        coordinator.beginImageSession(imageURL)
        coordinator.adoptTarget(.face)
        #expect(coordinator.beginSelection(replacing: replacementID, resetsTarget: false))
        var installedReplacementID: UUID?

        let didStartGeneration = coordinator.generate(
            from: sourceImage,
            sourcePoint: CGPoint(x: 0.6, y: 0.2),
            sourceOrientation: 6,
            imageURL: imageURL
        ) { _, replacementID in
            installedReplacementID = replacementID
        }
        #expect(didStartGeneration)

        try await eventually { installedReplacementID != nil }
        let request = try #require(await recorder.lastRequest)
        #expect(request.points == [AIMaskPromptPoint(x: 0.6, y: 0.2, isPositive: true)])
        #expect(request.orientation == 6)
        #expect(request.target == .face)
        #expect(installedReplacementID == replacementID)
        #expect(!coordinator.isSelecting)
        #expect(!coordinator.isGenerating)
        #expect(coordinator.replacingMaskID == nil)
    }

    @Test("refinement replays every point, replaces its mask, and stays active between clicks")
    func refinementStaysActive() async throws {
        let imageURL = URL(fileURLWithPath: "/tmp/ai-mask-refine.raw")
        let maskID = UUID()
        let recorder = AIMaskGeneratorRecorder(output: generatedMask(target: .person))
        let coordinator = AIMaskSelectionCoordinator { image, points, orientation, target, size in
            await recorder.generate(image, points, orientation, target, size)
        }
        coordinator.beginImageSession(imageURL)
        #expect(coordinator.beginRefinement(of: maskID, mode: .subtract))
        #expect(coordinator.isRefining)
        #expect(coordinator.pointMode == .subtract)
        var installedID: UUID?
        let points = [
            AIMaskPromptPoint(x: 0.4, y: 0.5, isPositive: true),
            AIMaskPromptPoint(x: 0.7, y: 0.2, isPositive: false),
        ]

        #expect(coordinator.generate(
            from: sourceImage,
            points: points,
            sourceOrientation: 1,
            imageURL: imageURL
        ) { _, id in installedID = id })

        try await eventually { installedID != nil }
        #expect(installedID == maskID)
        #expect(await recorder.lastRequest?.points == points)
        #expect(coordinator.isSelecting)
        #expect(coordinator.refiningMaskID == maskID)
        #expect(!coordinator.isGenerating)

        coordinator.cancelSelectionIfIdle()
        #expect(!coordinator.isSelecting)
        #expect(!coordinator.isRefining)
    }

    @Test("a failed generation keeps selection active for another click")
    func failureKeepsSelectionActive() async throws {
        let imageURL = URL(fileURLWithPath: "/tmp/ai-mask-failure.raw")
        let replacementID = UUID()
        let coordinator = AIMaskSelectionCoordinator { _, _, _, _, _ in
            throw TestGenerationError.failed
        }
        coordinator.beginImageSession(imageURL)
        #expect(coordinator.beginSelection(replacing: replacementID, resetsTarget: false))

        let didStartGeneration = coordinator.generate(
            from: sourceImage,
            sourcePoint: CGPoint(x: 0.5, y: 0.5),
            sourceOrientation: 1,
            imageURL: imageURL,
            onGenerated: { _, _ in Issue.record("Unexpected generated mask") }
        )
        #expect(didStartGeneration)

        try await eventually { coordinator.errorMessage != nil }
        #expect(coordinator.errorMessage == "Test generation failed.")
        #expect(coordinator.isSelecting)
        #expect(!coordinator.isGenerating)
        #expect(coordinator.replacingMaskID == replacementID)
    }

    @Test("a drag preview skips superseded positions and shows the latest")
    func previewRunsOnlyTheLatestPendingRequest() async throws {
        let imageURL = URL(fileURLWithPath: "/tmp/ai-mask-preview.raw")
        let previews = AIMaskPreviewRecorder(image: try previewImage(), delay: .milliseconds(60))
        let coordinator = AIMaskSelectionCoordinator(
            generator: { _, _, _, _, _ in throw TestGenerationError.failed },
            previewer: { _, points, _, size in await previews.preview(points, size) },
            prewarmer: { _, _ in }
        )
        coordinator.beginImageSession(imageURL)
        coordinator.adoptSelectionSize(.large)
        #expect(coordinator.beginSelection(replacing: nil, resetsTarget: false))

        let positions = [0.1, 0.2, 0.3].map { [AIMaskPromptPoint(x: $0, y: 0.5, isPositive: true)] }
        for points in positions {
            coordinator.updatePreview(from: sourceImage, points: points, imageURL: imageURL)
        }

        try await eventually { coordinator.preview?.points == positions[2] }
        #expect(await previews.requests.map(\.points) == [positions[0], positions[2]])
        #expect(await previews.requests.allSatisfy { $0.size == .large })
    }

    @Test("releasing replaces the preview with the generated mask, and stale previews never land")
    func generationSupersedesPreview() async throws {
        let imageURL = URL(fileURLWithPath: "/tmp/ai-mask-preview-release.raw")
        let previews = AIMaskPreviewRecorder(image: try previewImage(), delay: .milliseconds(80))
        let coordinator = AIMaskSelectionCoordinator(
            generator: { [output = generatedMask(target: .object)] _, _, _, _, _ in output },
            previewer: { _, points, _, size in await previews.preview(points, size) },
            prewarmer: { _, _ in }
        )
        coordinator.beginImageSession(imageURL)
        #expect(coordinator.beginSelection(replacing: nil, resetsTarget: true))
        let points = [AIMaskPromptPoint(x: 0.4, y: 0.4, isPositive: true)]
        coordinator.updatePreview(from: sourceImage, points: points, imageURL: imageURL)
        var generated = false

        #expect(coordinator.generate(
            from: sourceImage,
            points: points,
            sourceOrientation: 1,
            imageURL: imageURL
        ) { _, _ in generated = true })

        try await eventually { generated }
        try await Task.sleep(for: .milliseconds(120))
        #expect(coordinator.preview == nil)
        #expect(!coordinator.isSelecting)
    }

    @Test("a size change regenerates the mask in place without entering selection")
    func regenerateUsesSelectionSize() async throws {
        let imageURL = URL(fileURLWithPath: "/tmp/ai-mask-resize.raw")
        let maskID = UUID()
        let recorder = AIMaskGeneratorRecorder(output: generatedMask(target: .object))
        let coordinator = AIMaskSelectionCoordinator { image, points, orientation, target, size in
            await recorder.generate(image, points, orientation, target, size)
        }
        coordinator.beginImageSession(imageURL)
        coordinator.adoptSelectionSize(.small)
        let points = [AIMaskPromptPoint(x: 0.5, y: 0.5, isPositive: true)]
        var installedID: UUID?

        #expect(coordinator.regenerate(
            replacing: maskID,
            from: sourceImage,
            points: points,
            sourceOrientation: 1,
            imageURL: imageURL
        ) { _, id in installedID = id })

        try await eventually { installedID != nil }
        #expect(installedID == maskID)
        #expect(await recorder.lastRequest?.size == .small)
        #expect(!coordinator.isSelecting)

        // A new selection starts from Auto again.
        #expect(coordinator.beginSelection(replacing: nil, resetsTarget: true))
        #expect(coordinator.selectionSize == .automatic)
    }

    @Test("one-click Subject/Sky/Background generation runs without entering pick mode")
    func oneClickGenerationFlow() async throws {
        let imageURL = URL(fileURLWithPath: "/tmp/ai-mask-oneclick.raw")
        let recorder = AIMaskGeneratorRecorder(output: generatedMask(target: .sky))
        let coordinator = AIMaskSelectionCoordinator(
            generatorWithBox: { image, points, _, orientation, target, size in
                await recorder.generate(image, points, orientation, target, size)
            }
        )
        coordinator.beginImageSession(imageURL)
        var generatedTarget: AIMaskTarget?

        #expect(coordinator.generateOneClick(
            target: .sky,
            replacing: nil,
            from: sourceImage,
            sourceOrientation: 1,
            imageURL: imageURL
        ) { mask, _ in
            generatedTarget = mask.raster.target
        })

        try await eventually { generatedTarget != nil }
        #expect(generatedTarget == .sky)
        #expect(await recorder.lastRequest?.target == .sky)
        #expect(await recorder.lastRequest?.points.isEmpty == true)
        #expect(!coordinator.isSelecting)
        #expect(!coordinator.isGenerating)
    }

    @Test("box-prompted selection forwards promptBox and survives XMP encode/decode")
    func promptBoxRoundTripAndGeneration() async throws {
        let box = try #require(AIMaskPromptBox(rect: CGRect(x: 0.15, y: 0.25, width: 0.4, height: 0.5)))
        let decoded = try #require(AIMaskPromptBox.decode(box.encoded()))
        #expect(abs(decoded.x - box.x) < 1e-5)
        #expect(abs(decoded.y - box.y) < 1e-5)
        #expect(abs(decoded.width - box.width) < 1e-5)
        #expect(abs(decoded.height - box.height) < 1e-5)

        let imageURL = URL(fileURLWithPath: "/tmp/ai-mask-box.raw")
        let boxRecorder = AIMaskBoxRecorder(output: generatedMask(target: .object))
        let coordinator = AIMaskSelectionCoordinator(
            generatorWithBox: { _, points, promptBox, _, target, _ in
                await boxRecorder.record(points: points, box: promptBox, target: target)
            }
        )
        coordinator.beginImageSession(imageURL)
        #expect(coordinator.beginSelection(replacing: nil, resetsTarget: true))
        var completed = false

        #expect(coordinator.generate(
            from: sourceImage,
            points: [],
            box: box,
            sourceOrientation: 1,
            imageURL: imageURL
        ) { _, _ in completed = true })

        try await eventually { completed }
        #expect(await boxRecorder.lastBox == box)
        #expect(await boxRecorder.lastPoints.isEmpty)
    }

    @Test("Oklab Guided Filter snaps a blurry mask onto a sharp RGB guide edge")
    func oklabGuidedFilterSnapsToEdge() {
        let width = 48
        let height = 24
        var guideRGBA = [UInt8](repeating: 0, count: width * height * 4)
        var coarseMask = [Float](repeating: 0, count: width * height)

        // Sharp guide boundary at x = 24: bright blue sky on left, dark green trees on right.
        for y in 0..<height {
            for x in 0..<width {
                let idx = y * width + x
                let base = idx * 4
                if x < 24 {
                    guideRGBA[base] = 120
                    guideRGBA[base + 1] = 185
                    guideRGBA[base + 2] = 245
                    guideRGBA[base + 3] = 255
                } else {
                    guideRGBA[base] = 24
                    guideRGBA[base + 1] = 52
                    guideRGBA[base + 2] = 28
                    guideRGBA[base + 3] = 255
                }
                // Blurry coarse mask ramps lazily across x = 18...30.
                let t = Float(30 - x) / 12.0
                coarseMask[idx] = min(max(t, 0), 1)
            }
        }

        let refined = AIMaskGuidedFilter.refine(
            mask: coarseMask,
            guideRGBA: guideRGBA,
            width: width,
            height: height,
            radius: 6,
            epsilon: 1e-4
        )
        let row = 12 * width
        // Right before the edge (x = 22) tightens toward 1; right after (x = 26) toward 0;
        // and the 1-pixel step across the true guide boundary (x = 23 → 24) sharpens dramatically.
        #expect(refined[row + 22] > coarseMask[row + 22] + 0.1)
        #expect(refined[row + 26] < coarseMask[row + 26] - 0.1)
        #expect(refined[row + 23] - refined[row + 24] > (coarseMask[row + 23] - coarseMask[row + 24]) * 4)
        #expect(refined[row + 22] - refined[row + 26] > 0.55)
    }

    @Test("Fast subsampled Oklab Guided Filter sharpens full-resolution edges above 128px")
    func fastSubsampledGuidedFilterSnapsToEdge() {
        let width = 160
        let height = 96
        var guideRGBA = [UInt8](repeating: 0, count: width * height * 4)
        var coarseMask = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let idx = y * width + x
                let base = idx * 4
                if x < 80 {
                    guideRGBA[base] = 110; guideRGBA[base + 1] = 180; guideRGBA[base + 2] = 245; guideRGBA[base + 3] = 255
                } else {
                    guideRGBA[base] = 30; guideRGBA[base + 1] = 45; guideRGBA[base + 2] = 25; guideRGBA[base + 3] = 255
                }
                coarseMask[idx] = min(max(Float(92 - x) / 24.0, 0), 1)
            }
        }
        let refined = AIMaskGuidedFilter.refine(
            mask: coarseMask,
            guideRGBA: guideRGBA,
            width: width,
            height: height,
            radius: 8,
            epsilon: 1.5e-4
        )
        let row = 48 * width
        #expect(refined[row + 79] - refined[row + 80] > (coarseMask[row + 79] - coarseMask[row + 80]) * 6)
        #expect(refined[row + 76] > coarseMask[row + 76] + 0.08)
        #expect(refined[row + 84] < coarseMask[row + 84] - 0.07)
    }

    @Test("SkySeg score normalization rejects sky-free scenes and preserves sky contrast")
    func skyScoreNormalization() throws {
        let noSky = [Float](repeating: 0.08, count: 16)
        #expect(throws: AIMaskGeneratorError.noSkyFound) {
            _ = try SkySegmenter.normalizeScoreMap(noSky, side: 4)
        }

        var withSky = [Float](repeating: 0.02, count: 16)
        for i in 0..<8 { withSky[i] = 0.85 }
        let normalized = try SkySegmenter.normalizeScoreMap(withSky, side: 4)
        #expect(normalized[0] > 0.99)
        #expect(normalized[15] < 0.01)
    }

    @Test("SAM cleanup with box-only prompt drops stray islands outside the box")
    func samCleanupBoxOnlyDropsOutsideIslands() {
        let side = SAM2LowResolutionMask.side
        var logits = [Float](repeating: -8, count: side * side)
        for row in 40..<120 { for col in 40..<120 { logits[row * side + col] = 8 } }
        for row in 200..<220 { for col in 200..<220 { logits[row * side + col] = 8 } }
        let box = CGRect(x: 35.0 / Double(side), y: 35.0 / Double(side), width: 90.0 / Double(side), height: 90.0 / Double(side))

        let cleaned = SAM2MatteCleanup.cleaned(logits, points: [], box: box)
        #expect(cleaned[80 * side + 80] > 0)
        #expect(cleaned[210 * side + 210] < 0)
    }

    @Test("BiRefNet Lite, SkySeg, and SAM 2.1 Large pins pass verified downloader checks")
    func aiMaskModelCatalogPins() {
        let allArtifacts = AIMaskModelStore.BiRefNet.artifacts
            + AIMaskModelStore.SkySeg.artifacts
            + SAM2ModelStore.files.map(\.artifact)
        let ids = allArtifacts.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(AIMaskModelStore.BiRefNet.files.count == 5)
        #expect(AIMaskModelStore.SkySeg.files.count == 3)
        #expect(SAM2ModelStore.repository == "apple/coreml-sam2.1-large")
        #expect(SAM2ModelStore.files.count == 9)

        for artifact in allArtifacts {
            #expect(artifact.id.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 })
            #expect(artifact.sha256.count == 64)
            #expect(artifact.byteCount > 0)
            #expect(artifact.url.scheme == "https")
        }
    }

    private func previewImage() throws -> CGImage {
        try #require(AIMaskPreview.tintedImage(coverage: [255], width: 1, height: 1))
    }

    @Test("Missing-model generation error exposes missingModelKind for inline download and clears cleanly")
    func missingModelErrorExposesModelKind() async throws {
        let imageURL = URL(fileURLWithPath: "/tmp/sky-missing.jpg")
        let coordinator = AIMaskSelectionCoordinator(
            generator: { _, _, _, _, _ in
                throw AIMaskGeneratorError.skyModelUnavailable
            }
        )
        coordinator.beginImageSession(imageURL)

        let started = coordinator.generateOneClick(
            target: .sky,
            replacing: nil,
            from: sourceImage,
            sourceOrientation: 1,
            imageURL: imageURL
        ) { _, _ in }
        #expect(started)

        try await eventually { !coordinator.isGenerating }

        #expect(coordinator.errorMessage != nil)
        #expect(coordinator.missingModelKind == .sky)
        #expect(AIMaskGeneratorError.samModelUnavailable.missingModelKind == .object)
        #expect(AIMaskGeneratorError.subjectModelUnavailable.missingModelKind == .subject)
        #expect(AIMaskGeneratorError.noSkyFound.missingModelKind == nil)

        coordinator.clearError()
        #expect(coordinator.errorMessage == nil)
        #expect(coordinator.missingModelKind == nil)
    }

    @Test("Model manager overlay shows live progress, ready confirmation, and auto-dismisses")
    func modelManagerDownloadOverlayLifecycle() async throws {
        let manager = AIMaskModelManager(
            initialStates: [
                .subject: .notInstalled,
                .sky: .notInstalled,
                .object: .notInstalled,
            ],
            installer: { _, progress in
                progress(0.45)
                try await Task.sleep(for: .milliseconds(30))
                progress(0.95)
                try await Task.sleep(for: .milliseconds(30))
                progress(1.0)
            },
            readyDismissDelay: .milliseconds(80)
        )

        manager.download(.sky)
        #expect(manager.downloadOverlayBanner != nil)
        if case .downloading(let kinds, _, _) = manager.downloadOverlayBanner?.kind {
            #expect(kinds == [.sky])
        } else {
            Issue.record("Expected downloading overlay banner immediately after starting download")
        }

        try await eventually {
            if case .ready(let kinds) = manager.downloadOverlayBanner?.kind {
                return kinds == [.sky]
            }
            return false
        }
        #expect(manager.isInstalled(.sky))
        #expect(manager.downloadOverlayBanner?.title == "Sky Model Ready")
        #expect(manager.downloadOverlayBanner?.subtitle.contains("Masking tools can now be used") == true)

        try await eventually { manager.downloadOverlayBanner == nil }
    }

    @Test("Model manager overlay surfaces download failure and allows retry or dismissal")
    func modelManagerDownloadOverlayFailureAndRetry() async throws {
        let shouldFail = ManagedTestFlag(initial: true)
        let manager = AIMaskModelManager(
            initialStates: [
                .subject: .installed,
                .sky: .notInstalled,
                .object: .installed,
            ],
            installer: { _, progress in
                if await shouldFail.value {
                    throw TestGenerationError.failed
                }
                progress(1.0)
            },
            readyDismissDelay: .seconds(5)
        )

        manager.download(.sky)
        try await eventually {
            if case .failed(let kinds, _) = manager.downloadOverlayBanner?.kind {
                return kinds == [.sky]
            }
            return false
        }
        #expect(manager.downloadOverlayBanner?.subtitle == "Test generation failed.")

        await shouldFail.set(false)
        manager.retryOverlayDownloads([.sky])
        try await eventually {
            if case .ready(let kinds) = manager.downloadOverlayBanner?.kind {
                return kinds == [.sky]
            }
            return false
        }

        manager.dismissDownloadOverlay()
        #expect(manager.downloadOverlayBanner == nil)
    }

    @Test("SAM2MatteCleanup retains boxed object alongside disconnected positive refinement clicks")
    func sam2CleanupRetainsBoxedObjectWithPositiveClick() {
        let side = SAM2LowResolutionMask.side
        var logits = [Float](repeating: -2, count: side * side)
        // Object A inside prompt box (top-left quadrant)
        for y in 20..<60 {
            for x in 20..<60 {
                logits[y * side + x] = 3.0
            }
        }
        // Disconnected Object B under positive click (bottom-right quadrant)
        for y in 180..<220 {
            for x in 180..<220 {
                logits[y * side + x] = 3.0
            }
        }
        let box = CGRect(x: 0.05, y: 0.05, width: 0.25, height: 0.25)
        let points = [
            AIMaskPromptPoint(x: 200.0 / Double(side), y: 200.0 / Double(side), isPositive: true),
            AIMaskPromptPoint(x: 30.0 / Double(side), y: 30.0 / Double(side), isPositive: false),
        ]
        let cleaned = SAM2MatteCleanup.cleaned(logits, points: points, box: box)
        #expect(cleaned[40 * side + 40] > 0)
        #expect(cleaned[200 * side + 200] > 0)
    }

    @Test("SkySegmenter and Guided Filter sanitize FP16 NaN inputs without crashing")
    func aiMaskMathSanitizesNaN() throws {
        var rawScores = [Float](repeating: 0.6, count: 16)
        rawScores[3] = .nan
        let normalized = try SkySegmenter.normalizeScoreMap(rawScores, side: 4)
        #expect(normalized.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })
        #expect(normalized[3] == 0)

        let guideRGBA = [UInt8](repeating: 128, count: 16 * 4)
        var maskWithNaN = [Float](repeating: 0.5, count: 16)
        maskWithNaN[5] = .nan
        let refined = AIMaskGuidedFilter.refine(
            mask: maskWithNaN,
            guideRGBA: guideRGBA,
            width: 4,
            height: 4,
            radius: 1,
            epsilon: 1e-3
        )
        #expect(refined.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })
    }

    @Test("Failed one-click AI mask replacement restores previous target and clears replacingMaskID")
    func failedOneClickRestoresPreviousTarget() async throws {
        let imageURL = URL(fileURLWithPath: "/tmp/ai-mask-oneclick-fail.jpg")
        let existingMaskID = UUID()
        let coordinator = AIMaskSelectionCoordinator(
            generator: { _, _, _, _, _ in
                throw AIMaskGeneratorError.noSkyFound
            }
        )
        coordinator.beginImageSession(imageURL)
        coordinator.adoptTarget(.object)
        coordinator.adoptSelectionSize(.large)

        let started = coordinator.generateOneClick(
            target: .sky,
            replacing: existingMaskID,
            from: sourceImage,
            sourceOrientation: 1,
            imageURL: imageURL
        ) { _, _ in }
        #expect(started)

        try await eventually { !coordinator.isGenerating }
        #expect(coordinator.target == .object)
        #expect(coordinator.selectionSize == .large)
        #expect(coordinator.replacingMaskID == nil)
        #expect(coordinator.errorMessage != nil)
    }

    private var sourceImage: CIImage {
        CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 2, height: 2))
    }

    private func generatedMask(target: AIMaskTarget) -> GeneratedAIMask {
        GeneratedAIMask(raster: AIMaskGeometry(
            width: 1,
            height: 1,
            pngData: Data([1]),
            target: target
        ))
    }

    private func eventually(
        timeout: Duration = .seconds(30),
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            guard clock.now < deadline else {
                Issue.record("Timed out waiting for AI mask coordinator state")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor AIMaskGeneratorRecorder {
    struct Request: Sendable {
        let points: [AIMaskPromptPoint]
        let orientation: Int
        let target: AIMaskTarget
        let size: AIMaskSelectionSize
    }

    private let output: GeneratedAIMask
    private(set) var lastRequest: Request?

    init(output: GeneratedAIMask) {
        self.output = output
    }

    func generate(
        _ image: CIImage,
        _ points: [AIMaskPromptPoint],
        _ orientation: Int,
        _ target: AIMaskTarget,
        _ size: AIMaskSelectionSize
    ) -> GeneratedAIMask {
        lastRequest = Request(points: points, orientation: orientation, target: target, size: size)
        return output
    }
}

private actor AIMaskPreviewRecorder {
    struct Request: Sendable {
        let points: [AIMaskPromptPoint]
        let size: AIMaskSelectionSize
    }

    private let image: CGImage
    private let delay: Duration
    private(set) var requests: [Request] = []

    init(image: CGImage, delay: Duration) {
        self.image = image
        self.delay = delay
    }

    func preview(_ points: [AIMaskPromptPoint], _ size: AIMaskSelectionSize) async -> AIMaskPreview {
        requests.append(Request(points: points, size: size))
        try? await Task.sleep(for: delay)
        return AIMaskPreview(image: image, points: points)
    }
}

private actor AIMaskBoxRecorder {
    private let output: GeneratedAIMask
    private(set) var lastPoints: [AIMaskPromptPoint] = []
    private(set) var lastBox: AIMaskPromptBox?
    private(set) var lastTarget: AIMaskTarget?

    init(output: GeneratedAIMask) {
        self.output = output
    }

    func record(points: [AIMaskPromptPoint], box: AIMaskPromptBox?, target: AIMaskTarget) -> GeneratedAIMask {
        lastPoints = points
        lastBox = box
        lastTarget = target
        return output
    }
}

private enum TestGenerationError: LocalizedError {
    case failed

    var errorDescription: String? { "Test generation failed." }
}

private actor ManagedTestFlag {
    private(set) var value: Bool

    init(initial: Bool) {
        self.value = initial
    }

    func set(_ newValue: Bool) {
        value = newValue
    }
}
