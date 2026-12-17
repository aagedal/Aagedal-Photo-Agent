import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Batch description queue admission", .serialized)
struct DescriptionAssistantBatchApplyTests {
    @MainActor
    private func fixture() async throws -> (BrowserViewModel, CaptionDraftPersistenceQueue, URL, DescriptionAssistantProposal) {
        let photo = URL(fileURLWithPath: "/virtual/description-\(UUID().uuidString)/photo.jpg")
        let baseline = IPTCMetadata(title: "Original headline", description: "Original description")
        let queue = CaptionDraftPersistenceQueue(label: "description.batch.apply")
        queue.enqueue(operation: { throw CaptionWorkspaceFlushError.persistenceFailed("Hold queued work") })
        let model = BrowserViewModel(metadataReviewBaselineLoader: { image, _ in
            .init(metadata: baseline, sidecar: MetadataSidecar(sourceFile: image.lastPathComponent,
                pendingChanges: true, metadata: baseline, imageMetadataSnapshot: nil))
        }, metadataReviewCoordinator: CaptionWorkspaceFlushCoordinator(persistenceQueue: queue))
        model.currentFolderURL = photo.deletingLastPathComponent()
        model.images = [ImageFile(url: photo)]
        await model.prepareMetadataReviewEditor(for: photo)
        let editor = try #require(model.metadataReviewEditor(for: photo))
        let request = DescriptionAssistantRequest(imageURL: photo, editorLoadID: editor.id,
            originalDescription: baseline.description ?? "", action: .wording, language: .english)
        return (model, queue, photo, DescriptionAssistantProposal(request: request,
            text: "Suggested description", model: "Test model"))
    }

    @Test("A failed capture preserves all editor buffers and permits retrying the same proposal")
    @MainActor
    func captureFailureAndRetry() async throws {
        let (model, queue, photo, proposal) = try await fixture()
        let editorID = try #require(model.metadataReviewEditor(for: photo)?.id)
        model.updateMetadataReviewText("Unsaved headline", field: .headline, for: photo, editorID: editorID)
        // Preserve an explicit description buffer as well as unrelated unsaved input.
        model.updateMetadataReviewText("Original description", field: .description, for: photo, editorID: editorID)
        let before = try #require(model.metadataReviewEditor(for: photo))
        model.images = []
        #expect(throws: CaptionWorkspaceFlushError.self) {
            try model.queueReviewedDescription(proposal, text: "Reviewed suggestion")
        }
        let retained = try #require(model.metadataReviewEditor(for: photo))
        #expect(retained.draft == before.draft)
        #expect(retained.previous == before.previous)
        #expect(retained.textBuffers == before.textBuffers)
        #expect(retained.latestRequestID == before.latestRequestID)
        #expect(await queue.pendingCountWhenIdle() == 1)

        model.images = [ImageFile(url: photo)]
        #expect(try model.queueReviewedDescription(proposal, text: "Reviewed suggestion"))
        let admitted = try #require(model.metadataReviewEditor(for: photo))
        #expect(admitted.previous.description == "Reviewed suggestion")
        #expect(admitted.sidecar?.metadata.description == "Reviewed suggestion")
        #expect(admitted.sidecar?.metadata.title == "Unsaved headline")
        #expect(admitted.textBuffers.isEmpty)
        #expect(await queue.pendingCountWhenIdle() == 2)
    }

    @Test("Newer description edits reject a captured proposal without changing the live draft")
    @MainActor
    func newerDescriptionIsRetained() async throws {
        let (model, queue, photo, proposal) = try await fixture()
        let editorID = try #require(model.metadataReviewEditor(for: photo)?.id)
        model.updateMetadataReviewText("Newer user description", field: .description, for: photo, editorID: editorID)
        #expect(try !model.queueReviewedDescription(proposal, text: "Reviewed suggestion"))
        #expect(model.metadataReviewText(for: .description, imageURL: photo) == "Newer user description")
        #expect(await queue.pendingCountWhenIdle() == 1)
    }

    @Test("DescriptionAssistantImageInput renders active Anonymizer redactions instead of raw pixels")
    func imageInputRendersActiveRedaction() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("apa-desc-redact-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let photo = dir.appendingPathComponent("bright.png")
        let cs = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(
            data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 32 * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: 0.9, green: 0.2, blue: 0.2, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        let cg = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(photo as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cg, nil)
        #expect(CGImageDestinationFinalize(dest))

        var blackOut = CameraRawSettings()
        blackOut.anonymizer = AnonymizerSettings(amount: nil, blackOut: true)
        let immutableBlackOut = blackOut
        let access = ExportSavedRedactionAccess { _ in
            SavedDevelopState(persisted: immutableBlackOut, sidecar: immutableBlackOut)
        }

        let loaded = try DescriptionAssistantImageInput.load(
            photo,
            sidecarOrientation: { _ in nil },
            savedDevelopAccess: access
        )
        var pixel = [UInt8](repeating: 255, count: 4)
        let sampleCtx = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        sampleCtx.draw(loaded, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(pixel[0] < 10 && pixel[1] < 10 && pixel[2] < 10)
    }
}
