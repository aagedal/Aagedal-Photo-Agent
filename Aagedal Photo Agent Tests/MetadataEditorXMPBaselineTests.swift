import AppKit
import Foundation
import SwiftMediaMetadata
import Testing
@testable import Aagedal_Photo_Agent

private actor XMPBaselineWriteGate {
    private var continuation: CheckedContinuation<Void, Never>?
    var paused: Bool { continuation != nil }
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func resume() { continuation?.resume(); continuation = nil }
}

private nonisolated final class XMPBaselineHeldWriter: MetadataWriteEngine {
    let gate: XMPBaselineWriteGate
    init(gate: XMPBaselineWriteGate) { self.gate = gate }
    func writeFields(_ fields: [MetadataFieldKey: String], to urls: [URL], structuredData: StructuredWriteData) async throws {
        await gate.wait()
        try await SwiftExifWriteEngine().writeFields(fields, to: urls, structuredData: structuredData)
    }
    func writeFieldsToRenderedFiles(_ fields: [MetadataFieldKey: String], to urls: [URL], structuredData: StructuredWriteData) async throws {}
    func addRemoveListValues(add: [MetadataFieldKey: [String]], remove: [MetadataFieldKey: [String]], to urls: [URL]) async throws {}
    func writeRating(_ rating: StarRating, to urls: [URL]) async throws {}
    func writeLabel(_ label: ColorLabel, to urls: [URL]) async throws {}
    func writeOrientation(_ orientation: Int, to urls: [URL]) async throws {}
    func stripIPTCAndXMP(from urls: [URL]) async throws {}
    func copyMetadataToRenderedFile(from source: URL, to destination: URL, bakedCameraRaw: CameraRawSettings?) async throws {}
}

@Suite("Metadata editor exact loaded XMP baseline", .serialized)
@MainActor
struct MetadataEditorXMPBaselineTests {
    enum Route: String, CaseIterable, Sendable { case history, xmp, embedded }
    private struct Fixture {
        let folder: URL
        let image: URL
        let xmp: URL
        let json: URL
        let model: MetadataViewModel
    }
    private func fixture(masked: Bool = true, title: String = "Pending headline", writeEngine: any MetadataWriteEngine = SwiftExifWriteEngine()) throws -> Fixture {
        let folder = URL(fileURLWithPath: "/private/tmp/Editor-XMP-Baseline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = folder.appendingPathComponent("photo.png")
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: image)
        let pending = IPTCMetadata(title: title, description: "Keep pending caption")
        try MetadataSidecarService().saveSidecar(.init(sourceFile: image.lastPathComponent,
            pendingChanges: true, metadata: pending, imageMetadataSnapshot: nil), for: image, in: folder)
        if masked {
            var physical = pending
            var settings = CameraRawSettings(); settings.exposure2012 = 0.5
            var mask = MaskAdjustment(name: "QA ellipse", geometry: EllipseMaskGeometry())
            mask.exposure = 0.25
            settings.localAdjustments = [mask]
            physical.cameraRaw = settings; physical.exifOrientation = 6
            try XMPSidecarService().saveSidecar(metadata: physical, for: image)
        }
        return .init(folder: folder, image: image, xmp: image.deletingPathExtension().appendingPathExtension("xmp"),
            json: folder.appendingPathComponent(".photo_metadata/\(image.lastPathComponent).meta.json"),
            model: MetadataViewModel(readService: SwiftExifReadService(), writeEngine: writeEngine,
                variableOptions: { .init(ordinaryMode: .writeToXMPSidecar, credentialMode: .writeToXMPSidecar,
                    rawMode: .writeToXMPSidecar, credentialRawMode: .writeToXMPSidecar, initials: "QA",
                    addJobIDToKeywords: false, approvedKeywords: [:], strictKeywords: false) }))
    }
    private func load(_ model: MetadataViewModel, image: URL, folder: URL) async throws {
        model.loadMetadata(for: [ImageFile(url: image)], folderURL: folder)
        let deadline = ContinuousClock.now + .seconds(10)
        while model.isLoading, ContinuousClock.now < deadline { await Task.yield() }
        try #require(!model.isLoading)
        try #require(model.metadata != nil)
    }
    private func save(_ fixture: Fixture, route: Route) async -> MetadataCommitResult {
        if route == .history {
            fixture.model.saveToSidecar()
            let deadline = ContinuousClock.now + .seconds(10)
            while fixture.model.isSaving, ContinuousClock.now < deadline { await Task.yield() }
            if fixture.model.isSaving { return .failed(message: "Timed out") }
            return fixture.model.saveError.map { .failed(message: $0) } ?? .succeeded
        }
        return await withCheckedContinuation { continuation in
            fixture.model.commitEditsReportingResult(mode: route == .xmp ? .writeToXMPSidecar : .writeToFile) {
                continuation.resume(returning: $0)
            }
        }
    }
    private func record(_ f: Fixture) throws -> MetadataSidecar {
        try #require(MetadataSidecarService().loadSidecar(for: f.image, in: f.folder))
    }

    @Test("Unchanged masked XMP admits all three save routes and their subsequent own writes", arguments: Route.allCases)
    func unchangedMaskedAndRepeatedSave(route: Route) async throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.folder) }
        try await load(f.model, image: f.image, folder: f.folder)
        let reparsed = try #require(XMPSidecarService().loadSidecar(for: f.image))
        // Mask identities are restored from CorrectionSyncID, so a reparse is now stable; the
        // save routes below must still work from the loaded bytes, not parsed equality.
        #expect(f.model.xmpMetadata?.cameraRaw?.localAdjustments?.map(\.id)
            == reparsed.cameraRaw?.localAdjustments?.map(\.id))
        try #require(f.model.editingMetadata.cameraRaw?.localAdjustments?.count == 1)
        f.model.editingMetadata.cameraRaw?.exposure2012 = 0.75
        f.model.markChanged()
        #expect(await save(f, route: route) == .succeeded)
        var physical = try #require(XMPSidecarService().loadSidecar(for: f.image))
        #expect(physical.cameraRaw?.exposure2012 == 0.75)
        #expect(physical.cameraRaw?.localAdjustments?.count == 1)
        #expect(physical.description == "Keep pending caption")
        #expect(physical.exifOrientation == 6)
        if route == .history {
            #expect(try record(f).imageMetadataSnapshot == nil)
            #expect(try record(f).pendingChanges)
        }
        f.model.editingMetadata.title = "Second own save"
        f.model.markChanged()
        #expect(await save(f, route: route) == .succeeded)
        physical = try #require(XMPSidecarService().loadSidecar(for: f.image))
        #expect(physical.title == "Second own save")
        #expect(physical.cameraRaw?.exposure2012 == 0.75)
        #expect(physical.cameraRaw?.localAdjustments?.count == 1)
        #expect(try record(f).metadata.description == "Keep pending caption")
    }

    @Test("External XMP edits are refused against loaded bytes before either destination changes", arguments: Route.allCases)
    func externalChangedBytes(route: Route) async throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.folder) }
        try await load(f.model, image: f.image, folder: f.folder)
        var external = try #require(XMPSidecarService().loadSidecar(for: f.image))
        external.cameraRaw?.exposure2012 = 1.5; external.credit = "Independent writer"
        try XMPSidecarService().saveSidecar(metadata: external, for: f.image)
        let imageBytes = try Data(contentsOf: f.image), xmpBytes = try Data(contentsOf: f.xmp), jsonBytes = try Data(contentsOf: f.json)
        f.model.editingMetadata.title = "Unsaved editor change"; f.model.markChanged()
        let result = await save(f, route: route)
        guard case .failed(let message) = result else { Issue.record("Expected stale loaded revision failure"); return }
        #expect(message.contains("changed"))
        #expect(try Data(contentsOf: f.image) == imageBytes)
        #expect(try Data(contentsOf: f.xmp) == xmpBytes)
        #expect(try Data(contentsOf: f.json) == jsonBytes)
        #expect(f.model.editingMetadata.title == "Unsaved editor change")
    }

    @Test("Loaded absence is evidence; external XMP creation cannot become a fresh save baseline", arguments: Route.allCases)
    func externalCreation(route: Route) async throws {
        let f = try fixture(masked: false); defer { try? FileManager.default.removeItem(at: f.folder) }
        try await load(f.model, image: f.image, folder: f.folder)
        try XMPSidecarService().saveSidecar(metadata: IPTCMetadata(title: "External created carrier"), for: f.image)
        let before = try Data(contentsOf: f.xmp), json = try Data(contentsOf: f.json), image = try Data(contentsOf: f.image)
        f.model.editingMetadata.title = "My edit"; f.model.markChanged()
        guard case .failed = await save(f, route: route) else { Issue.record("Expected newly created XMP conflict"); return }
        #expect(try Data(contentsOf: f.xmp) == before)
        #expect(try Data(contentsOf: f.json) == json)
        #expect(try Data(contentsOf: f.image) == image)
    }

    @Test("Verified Caption mirror advances exact evidence without changing loaded mask identity")
    func captionThenTechnicalSave() async throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.folder) }
        try await load(f.model, image: f.image, folder: f.folder)
        f.model.editingMetadata.title = "Caption saved headline"; f.model.markChanged()
        let capture = try #require(try f.model.captureCaptionDraftPersistence())
        try await capture.persistAsync()
        f.model.editingMetadata.cameraRaw?.exposure2012 = 0.8; f.model.markChanged()
        #expect(await save(f, route: .xmp) == .succeeded)
        #expect(XMPSidecarService().loadSidecar(for: f.image)?.cameraRaw?.exposure2012 == 0.8)
    }

    @Test("Caption receipt never blesses external technical changes over the editor baseline")
    func captionPreservingExternalDevelopCannotAuthorizeOldEditor() async throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.folder) }
        try await load(f.model, image: f.image, folder: f.folder)
        var external = try #require(XMPSidecarService().loadSidecar(for: f.image))
        external.cameraRaw?.exposure2012 = 1.5
        var replacement = MaskAdjustment(name: "External replacement", geometry: EllipseMaskGeometry()); replacement.exposure = 0.9
        external.cameraRaw?.localAdjustments = [replacement]
        try XMPSidecarService().saveSidecar(metadata: external, for: f.image)
        f.model.editingMetadata.title = "New caption"; f.model.markChanged()
        let capture = try #require(try f.model.captureCaptionDraftPersistence())
        try await capture.persistAsync()
        let preserved = try Data(contentsOf: f.xmp), json = try Data(contentsOf: f.json)
        f.model.editingMetadata.cameraRaw?.exposure2012 = 0.8; f.model.markChanged()
        guard case .failed(let message) = await save(f, route: .xmp) else { Issue.record("Expected old technical editor conflict"); return }
        #expect(message.contains("technical metadata changed"))
        #expect(try Data(contentsOf: f.xmp) == preserved)
        #expect(try Data(contentsOf: f.json) == json)
    }

    @Test("Old write completion cannot replace another photo's loaded exact evidence")
    func selectionChangeDuringWrite() async throws {
        let gate = XMPBaselineWriteGate()
        let a = try fixture(writeEngine: XMPBaselineHeldWriter(gate: gate))
        let b = try fixture()
        defer { try? FileManager.default.removeItem(at: a.folder); try? FileManager.default.removeItem(at: b.folder) }
        try await load(a.model, image: a.image, folder: a.folder)
        a.model.editingMetadata.title = "A saved"; a.model.markChanged()
        let writing = Task { await save(a, route: .embedded) }
        let deadline = ContinuousClock.now + .seconds(10)
        while !(await gate.paused), ContinuousClock.now < deadline { await Task.yield() }
        try #require(await gate.paused)
        try await load(a.model, image: b.image, folder: b.folder)
        let selectedMetadata = a.model.editingMetadata
        await gate.resume()
        #expect(await writing.value == .succeeded)
        #expect(a.model.editingMetadata == selectedMetadata)
        a.model.editingMetadata.title = "B new title"; a.model.markChanged()
        let selected = Fixture(folder: b.folder, image: b.image, xmp: b.xmp, json: b.json, model: a.model)
        #expect(await save(selected, route: .xmp) == .succeeded)
        #expect(XMPSidecarService().loadSidecar(for: b.image)?.title == "B new title")
    }

    @Test("Missing read evidence remains a visible failure, never inferred absence")
    func unavailableEvidence() async throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.folder) }
        let facts = MetadataEditorSourceFacts(imageURL: f.image, xmpMetadata: XMPSidecarService().loadSidecar(for: f.image),
            appSidecar: try record(f), reconciliationVerdict: nil)
        let model = MetadataViewModel(readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine(),
            editorReadService: MetadataEditorReadService(access: .init(read: { _, _, _, _ in facts })))
        try await load(model, image: f.image, folder: f.folder)
        model.editingMetadata.title = "Must stay unsaved"; model.markChanged()
        let before = try Data(contentsOf: f.xmp)
        let result = await save(.init(folder: f.folder, image: f.image, xmp: f.xmp, json: f.json, model: model), route: .history)
        guard case .failed(let message) = result else { Issue.record("Expected missing evidence failure"); return }
        #expect(message.localizedCaseInsensitiveContains("reload"))
        #expect(try Data(contentsOf: f.xmp) == before)
    }
    @Test("Variable completion cannot bless preserved external Develop state for an old editor")
    func variablePreservingExternalDevelopCannotAuthorizeOldEditor() async throws {
        let f = try fixture(title: "{filename}"); defer { try? FileManager.default.removeItem(at: f.folder) }
        try await load(f.model, image: f.image, folder: f.folder)
        var external = try #require(XMPSidecarService().loadSidecar(for: f.image))
        external.cameraRaw?.exposure2012 = 1.5
        var replacement = MaskAdjustment(name: "External replacement", geometry: EllipseMaskGeometry()); replacement.exposure = 0.9
        external.cameraRaw?.localAdjustments = [replacement]
        try XMPSidecarService().saveSidecar(metadata: external, for: f.image)
        f.model.processVariablesForImages([ImageFile(url: f.image)])
        await f.model.waitForVariableProcessing()
        let outcome = try #require(f.model.variableBatchOutcome)
        try #require(outcome.results.count == 1)
        #expect(outcome.results[0].completed)
        #expect(f.model.saveError?.contains("Reload") == true)
        #expect(XMPSidecarService().loadSidecar(for: f.image)?.title == "photo")
        #expect(XMPSidecarService().loadSidecar(for: f.image)?.cameraRaw?.exposure2012 == 1.5)
        let preserved = try Data(contentsOf: f.xmp), json = try Data(contentsOf: f.json)
        f.model.editingMetadata.cameraRaw?.exposure2012 = 0.8; f.model.markChanged()
        guard case .failed(let message) = await save(f, route: .xmp) else { Issue.record("Expected reload after preserved technical revision"); return }
        #expect(message.contains("Reload"))
        #expect(try Data(contentsOf: f.xmp) == preserved)
        #expect(try Data(contentsOf: f.json) == json)
    }

    @Test("Keyword and person picks made while the editor loads are applied and saved after the load")
    func picksDuringLoadAreAppliedAfterLoad() async throws {
        let f = try fixture(masked: false); defer { try? FileManager.default.removeItem(at: f.folder) }
        f.model.loadMetadata(for: [ImageFile(url: f.image)], folderURL: f.folder)
        try #require(f.model.isEditorLoading)
        #expect(f.model.isShowingLoadPlaceholder)
        var commits = 0
        #expect(!f.model.hasDeferredEditorActions)
        f.model.performAfterEditorLoad(commit: { commits += 1 }) { f.model.appendKeywords(["Picked"]) > 0 }
        f.model.performAfterEditorLoad(commit: { commits += 1 }) { f.model.appendPersonShown(["Doe, Jane"]) > 0 }
        #expect(f.model.editingMetadata.keywords.isEmpty)
        // Queued picks are edits a Caption flush must not navigate away from.
        #expect(f.model.hasDeferredEditorActions)
        await f.model.waitForMetadataLoad()
        #expect(!f.model.hasDeferredEditorActions)
        #expect(!f.model.isEditorLoading)
        #expect(f.model.editingMetadata.title == "Pending headline")
        #expect(f.model.editingMetadata.keywords == ["Picked"])
        #expect(f.model.editingMetadata.personShown == ["Doe, Jane"])
        #expect(commits == 1)
        #expect(await save(f, route: .xmp) == .succeeded)
        let physical = try #require(XMPSidecarService().loadSidecar(for: f.image))
        #expect(physical.keywords == ["Picked"])
        #expect(physical.personShown == ["Doe, Jane"])
    }

    @Test("A Caption-held photo survives the browser's emptied selection load until released")
    func heldSelectionSurvivesEmptiedBrowserSelection() async throws {
        let f = try fixture(masked: false); defer { try? FileManager.default.removeItem(at: f.folder) }
        f.model.loadMetadata(for: [ImageFile(url: f.image)], folderURL: f.folder)
        await f.model.waitForMetadataLoad()
        f.model.editingMetadata.title = "Uncaptured draft"
        f.model.markChanged()
        f.model.holdSelection(on: f.image.standardizedFileURL)
        f.model.loadSelectionMetadata(for: [], folderURL: f.folder)
        #expect(f.model.selectedURLs == [f.image])
        #expect(f.model.editingMetadata.title == "Uncaptured draft")
        // Reselecting the held photo when it returns to the filter must not reload over it either.
        f.model.loadSelectionMetadata(for: [ImageFile(url: f.image)], folderURL: f.folder)
        #expect(!f.model.isLoading)
        #expect(f.model.editingMetadata.title == "Uncaptured draft")
        f.model.releaseSelectionHold()
        f.model.loadSelectionMetadata(for: [], folderURL: f.folder)
        #expect(f.model.selectedURLs.isEmpty)
    }

    @Test("A load that bails out early still ends, so queued picks cannot block flushes forever")
    func earlyReturningLoadStillEnds() async throws {
        let f = try fixture(masked: false); defer { try? FileManager.default.removeItem(at: f.folder) }
        f.model.loadMetadata(for: [ImageFile(url: f.image)], folderURL: f.folder)
        f.model.performAfterEditorLoad(commit: {}) { f.model.appendKeywords(["Queued"]) > 0 }
        #expect(f.model.hasDeferredEditorActions)
        // The folder moving under the in-flight request makes it return before its normal tail.
        f.model.currentFolderURL = f.folder.appendingPathComponent("elsewhere", isDirectory: true)
        await f.model.waitForMetadataLoad()
        #expect(!f.model.isLoading)
        #expect(!f.model.hasDeferredEditorActions)
    }

    @Test("Picks deferred for one photo are dropped when the selection moves to another photo")
    func deferredPicksDroppedOnSelectionChange() async throws {
        let f = try fixture(masked: false); defer { try? FileManager.default.removeItem(at: f.folder) }
        let other = f.folder.appendingPathComponent("other.png")
        try FileManager.default.copyItem(at: f.image, to: other)
        f.model.loadMetadata(for: [ImageFile(url: f.image)], folderURL: f.folder)
        var commits = 0
        f.model.performAfterEditorLoad(commit: { commits += 1 }) { f.model.appendKeywords(["Wrong photo"]) > 0 }
        #expect(f.model.hasDeferredEditorActions)
        f.model.loadMetadata(for: [ImageFile(url: other)], folderURL: f.folder)
        #expect(!f.model.hasDeferredEditorActions)
        await f.model.waitForMetadataLoad()
        #expect(f.model.selectedURLs == [other])
        #expect(f.model.editingMetadata.keywords.isEmpty)
        #expect(commits == 0)
    }

    @Test("Departing save during an in-flight same-photo passive reload keeps verified XMP and history baselines")
    func departingSaveDuringSamePhotoPassiveReload() async throws {
        let f = try fixture(masked: true); defer { try? FileManager.default.removeItem(at: f.folder) }
        try await load(f.model, image: f.image, folder: f.folder)
        // Establish non-empty sidecar history on disk (as after a prior metadata/develop save).
        f.model.editingMetadata.title = "First saved title"
        f.model.markChanged()
        #expect(await save(f, route: .embedded) == .succeeded)
        try #require(!f.model.sidecarHistory.isEmpty)

        // Start a passive same-photo reload while unsaved edits are present and immediately
        // save as if the user clicked another item before the reload finished.
        f.model.editingMetadata.title = "Edited before reload finished"
        f.model.markChanged()
        f.model.loadMetadata(for: [ImageFile(url: f.image)], folderURL: f.folder, preservingUnsavedEdits: true)
        try #require(f.model.isLoading)
        #expect(!f.model.isShowingLoadPlaceholder)
        #expect(await save(f, route: .embedded) == .succeeded)
        await f.model.waitForMetadataLoad()
        #expect(try record(f).metadata.title == "Edited before reload finished")
    }

    @Test("Departing save during an in-flight same-photo reload keeps a pending draft when disk XMP changed externally")
    func departingSaveDuringReloadFallsBackToDraftOnExternalXMPChange() async throws {
        let f = try fixture(masked: true); defer { try? FileManager.default.removeItem(at: f.folder) }
        try await load(f.model, image: f.image, folder: f.folder)
        f.model.editingMetadata.title = "First saved title"
        f.model.markChanged()
        #expect(await save(f, route: .embedded) == .succeeded)
        try #require(!f.model.sidecarHistory.isEmpty)

        // Simulate an external edit modifying the XMP sidecar, triggering a passive reload.
        var external = try #require(XMPSidecarService().loadSidecar(for: f.image))
        external.cameraRaw?.exposure2012 = 1.75
        try XMPSidecarService().saveSidecar(metadata: external, for: f.image)

        f.model.editingMetadata.description = "Must not be discarded"
        f.model.markChanged()
        f.model.loadMetadata(for: [ImageFile(url: f.image)], folderURL: f.folder, preservingUnsavedEdits: true)
        try #require(f.model.isLoading)

        let outcome = await withCheckedContinuation { continuation in
            f.model.commitDepartingEditor { continuation.resume(returning: $0) }
        }
        guard case .keptAsDraft(let message) = outcome else {
            Issue.record("Expected pending draft fallback, got \(outcome)")
            return
        }
        #expect(!message.contains("XMP revision could not be verified"))
        let saved = try record(f)
        #expect(saved.pendingChanges)
        #expect(saved.metadata.description == "Must not be discarded")
    }

    @Test("Embedded metadata save updates source revision baseline so auto-refresh sees an echo and Develop can save")
    func embeddedSaveUpdatesSourceRevisionBaseline() async throws {
        let f = try fixture(masked: false); defer { try? FileManager.default.removeItem(at: f.folder) }
        try await load(f.model, image: f.image, folder: f.folder)
        #expect(await f.model.diskMatchesEditorBaseline(for: f.image))

        f.model.editingMetadata.title = "Embedded headline"
        f.model.markChanged()
        #expect(await save(f, route: .embedded) == .succeeded)
        #expect(await f.model.diskMatchesEditorBaseline(for: f.image))

        // A Primary Develop save immediately after an embedded metadata save must succeed against
        // the updated source revision instead of reporting that the file changed externally.
        var develop = CameraRawSettings()
        develop.exposure2012 = 0.5
        f.model.editingMetadata.cameraRaw = develop
        f.model.markChanged()
        let developOutcome = await withCheckedContinuation { continuation in
            f.model.commitPrimaryDevelopEdits(mode: .writeToXMPSidecar) { continuation.resume(returning: $0) }
        }
        #expect(developOutcome == .succeeded)
        #expect(XMPSidecarService().loadSidecar(for: f.image)?.cameraRaw?.exposure2012 == 0.5)
    }

    @Test("Edits started during a passive same-photo reload survive reload completion and save cleanly")
    func editStartedDuringPassiveReloadSurvivesCompletion() async throws {
        let f = try fixture(masked: false); defer { try? FileManager.default.removeItem(at: f.folder) }
        try await load(f.model, image: f.image, folder: f.folder)
        #expect(!f.model.hasUnpersistedEditorChanges)

        f.model.loadMetadata(for: [ImageFile(url: f.image)], folderURL: f.folder, preservingUnsavedEdits: true)
        try #require(f.model.isLoading)
        f.model.editingMetadata.title = "Typed mid-reload"
        f.model.markChanged()

        await f.model.waitForMetadataLoad()
        #expect(f.model.editingMetadata.title == "Typed mid-reload")
        #expect(f.model.hasUnpersistedEditorChanges)
        #expect(await save(f, route: .embedded) == .succeeded)
        #expect(try record(f).metadata.title == "Typed mid-reload")
    }

    @Test("Typing a newer edit while an embedded save is completing advances baselines so the next save succeeds")
    func editDuringInFlightEmbeddedSaveAdvancesBaselines() async throws {
        let gate = XMPBaselineWriteGate()
        let f = try fixture(masked: true, writeEngine: XMPBaselineHeldWriter(gate: gate))
        defer { try? FileManager.default.removeItem(at: f.folder) }
        try await load(f.model, image: f.image, folder: f.folder)

        f.model.editingMetadata.title = "First edit"
        f.model.markChanged()
        let firstSave = Task { await save(f, route: .embedded) }
        let deadline = ContinuousClock.now + .seconds(10)
        while !(await gate.paused), ContinuousClock.now < deadline { await Task.yield() }
        try #require(await gate.paused)

        // User keeps typing while the first save is finishing.
        f.model.editingMetadata.title = "Second edit"
        f.model.markChanged()
        await gate.resume()
        #expect(await firstSave.value == .succeeded)
        #expect(f.model.editingMetadata.title == "Second edit")
        #expect(f.model.hasUnpersistedEditorChanges)

        // Saving the second edit must use the advanced baselines from the first save.
        let secondSave = Task { await save(f, route: .embedded) }
        while !(await gate.paused), ContinuousClock.now < deadline { await Task.yield() }
        try #require(await gate.paused)
        await gate.resume()
        #expect(await secondSave.value == .succeeded)
        #expect(try record(f).metadata.title == "Second edit")
    }

    @Test("Saving during an in-flight passive reload cancels the stale reload so post-save UI and baselines survive", arguments: Route.allCases)
    func saveDuringPassiveReloadCancelsStaleReloadAndKeepsPostSaveState(route: Route) async throws {
        let f = try fixture(masked: true); defer { try? FileManager.default.removeItem(at: f.folder) }
        try await load(f.model, image: f.image, folder: f.folder)

        f.model.editingMetadata.title = "Saved during reload"
        f.model.markChanged()
        f.model.loadMetadata(for: [ImageFile(url: f.image)], folderURL: f.folder, preservingUnsavedEdits: true)
        try #require(f.model.isLoading)

        #expect(await save(f, route: route) == .succeeded)
        await f.model.waitForMetadataLoad()

        #expect(!f.model.isLoading)
        #expect(f.model.editingMetadata.title == "Saved during reload")
        #expect(await f.model.diskMatchesEditorBaseline(for: f.image))

        // A follow-up edit immediately after must still save cleanly against the post-save baseline.
        f.model.editingMetadata.description = "Follow-up after reload-interrupted save"
        f.model.markChanged()
        #expect(await save(f, route: route) == .succeeded)
        #expect(try record(f).metadata.description == "Follow-up after reload-interrupted save")
    }

    @Test("Capturing a Caption draft during an in-flight passive reload keeps the draft and receipt intact")
    func captionCaptureDuringPassiveReloadSurvivesReload() async throws {
        let f = try fixture(masked: true); defer { try? FileManager.default.removeItem(at: f.folder) }
        try await load(f.model, image: f.image, folder: f.folder)

        f.model.editingMetadata.title = "Caption captured mid-reload"
        f.model.markChanged()
        f.model.loadMetadata(for: [ImageFile(url: f.image)], folderURL: f.folder, preservingUnsavedEdits: true)
        try #require(f.model.isLoading)

        let capture = try #require(try f.model.captureCaptionDraftPersistence())
        try await capture.persistAsync()
        await f.model.waitForMetadataLoad()

        #expect(!f.model.isLoading)
        #expect(f.model.editingMetadata.title == "Caption captured mid-reload")
        f.model.editingMetadata.cameraRaw?.exposure2012 = 0.85
        f.model.markChanged()
        #expect(await save(f, route: .xmp) == .succeeded)
        #expect(XMPSidecarService().loadSidecar(for: f.image)?.cameraRaw?.exposure2012 == 0.85)
    }

    @Test("Passive reload completing while unsaved edits are open never blesses external XMP changes", arguments: Route.allCases)
    func passiveReloadCompletionNeverBlessesExternalXMPChangeOverUnsavedEdits(route: Route) async throws {
        let f = try fixture(masked: true); defer { try? FileManager.default.removeItem(at: f.folder) }
        try await load(f.model, image: f.image, folder: f.folder)

        // External app (e.g. ACR) updates Develop settings and masks on disk.
        var external = try #require(XMPSidecarService().loadSidecar(for: f.image))
        external.cameraRaw?.exposure2012 = 1.75
        var externalMask = MaskAdjustment(name: "External ACR mask", geometry: EllipseMaskGeometry())
        externalMask.exposure = 0.9
        external.cameraRaw?.localAdjustments = [externalMask]
        try XMPSidecarService().saveSidecar(metadata: external, for: f.image)
        let externalXMPBytes = try Data(contentsOf: f.xmp)

        // Start a passive reload and type an edit while it runs; then let the reload complete.
        f.model.loadMetadata(for: [ImageFile(url: f.image)], folderURL: f.folder, preservingUnsavedEdits: true)
        try #require(f.model.isLoading)
        f.model.editingMetadata.title = "Typed while external XMP reloaded"
        f.model.markChanged()
        await f.model.waitForMetadataLoad()

        #expect(f.model.editingMetadata.title == "Typed while external XMP reloaded")
        #expect(f.model.hasUnpersistedEditorChanges)

        // Saving must refuse the stale baseline instead of overwriting ACR's external Develop edits.
        guard case .failed = await save(f, route: route) else {
            Issue.record("Expected stale XMP conflict after passive reload preserved unsaved edits")
            return
        }
        #expect(try Data(contentsOf: f.xmp) == externalXMPBytes)

        // Departing still preserves the user's caption as a pending draft while preserving
        // ACR's external Develop settings and masks in the XMP sidecar.
        let outcome = await withCheckedContinuation { continuation in
            f.model.commitDepartingEditor { continuation.resume(returning: $0) }
        }
        guard case .keptAsDraft = outcome else {
            Issue.record("Expected pending draft fallback, got \(outcome)")
            return
        }
        let mirroredXMP = try #require(XMPSidecarService().loadSidecar(for: f.image))
        #expect(mirroredXMP.cameraRaw?.exposure2012 == 1.75)
        #expect(mirroredXMP.cameraRaw?.localAdjustments?.map(\.name) == ["External ACR mask"])
        let savedDraft = try record(f)
        #expect(savedDraft.pendingChanges)
        #expect(savedDraft.metadata.title == "Typed while external XMP reloaded")
    }

    @Test("Passive same-photo reload started during an in-flight embedded save waits for the save to finish")
    func passiveReloadDuringInFlightSaveWaitsSoBaselinesAdvance() async throws {
        let gate = XMPBaselineWriteGate()
        let f = try fixture(masked: true, writeEngine: XMPBaselineHeldWriter(gate: gate))
        defer { try? FileManager.default.removeItem(at: f.folder) }
        try await load(f.model, image: f.image, folder: f.folder)

        f.model.editingMetadata.title = "In-flight save title"
        f.model.markChanged()
        let saveTask = Task { await save(f, route: .embedded) }
        let deadline = ContinuousClock.now + .seconds(10)
        while !(await gate.paused), ContinuousClock.now < deadline { await Task.yield() }
        try #require(await gate.paused)

        // Trigger a passive same-photo reload while the embedded save is still writing.
        f.model.loadMetadata(for: [ImageFile(url: f.image)], folderURL: f.folder, preservingUnsavedEdits: true)

        await gate.resume()
        #expect(await saveTask.value == .succeeded)
        await f.model.waitForMetadataLoad()

        #expect(f.model.editingMetadata.title == "In-flight save title")
        #expect(await f.model.diskMatchesEditorBaseline(for: f.image))

        // A follow-up save must succeed cleanly without stale-baseline failures.
        f.model.editingMetadata.title = "Second save after waited reload"
        f.model.markChanged()
        let secondSave = Task { await save(f, route: .embedded) }
        while !(await gate.paused), ContinuousClock.now < deadline { await Task.yield() }
        try #require(await gate.paused)
        await gate.resume()
        #expect(await secondSave.value == .succeeded)
        #expect(try record(f).metadata.title == "Second save after waited reload")
    }

}
