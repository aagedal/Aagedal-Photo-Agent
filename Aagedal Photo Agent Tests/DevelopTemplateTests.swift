import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Develop templates")
struct DevelopTemplateTests {

    @Test("Existing editor binds its inventory root across folder switches and reloads",
          arguments: ["beforeOpen", "afterOpen", "sameRoot"])
    @MainActor
    func editorStorageRootConflict(timing: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("First")
        let second = root.appendingPathComponent("Second")
        let alias = root.appendingPathComponent("Selected")
        let firstStorage = DevelopTemplateStorageService(directoryURL: first)
        let secondStorage = DevelopTemplateStorageService(directoryURL: second)
        let original = DevelopTemplate(name: "Original")
        let peer = DevelopTemplate(name: "Shortcut owner", shortcutSlot: 2)
        for storage in [firstStorage, secondStorage] {
            try storage.save(original)
            try storage.save(peer)
        }
        let tracked = [first, second].flatMap { directory in
            [original.id, peer.id].map { directory.appendingPathComponent("\($0.uuidString).json") }
        }
        let before = try tracked.map { try Data(contentsOf: $0) }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)
        let editor = DevelopTemplateViewModel(storage: DevelopTemplateStorageService(directoryURL: alias))
        await withCheckedContinuation { continuation in
            editor.loadTemplates { _ in continuation.resume() }
        }
        if timing != "beforeOpen" { editor.startEditing(original) }
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(
            at: alias, withDestinationURL: timing == "sameRoot" ? first : second
        )
        if timing == "beforeOpen" { editor.startEditing(original) }
        editor.editingTemplate.name = "Retained draft"
        editor.editingTemplate.shortcutSlot = 2
        if timing != "sameRoot" {
            editor.deleteTemplate(original)
            let deadline = ContinuousClock.now + .seconds(10)
            while editor.errorMessage == nil {
                guard ContinuousClock.now < deadline else {
                    Issue.record("Root-bound delete did not complete"); return
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(editor.errorMessage?.contains("folder changed") == true)
            #expect(try tracked.map { try Data(contentsOf: $0) } == before)
            // Refusal did not read the new root, so it cannot authorize a retry.
            editor.deleteTemplate(original)
            #expect(editor.errorMessage == "Reload the template list before deleting.")
            #expect(try tracked.map { try Data(contentsOf: $0) } == before)
        }
        // Refreshing a list cannot replace the open editor's original root.
        await withCheckedContinuation { continuation in
            editor.loadTemplates { _ in continuation.resume() }
        }
        let result = await editor.saveEditingTemplate()
        if timing == "sameRoot" {
            guard case .success = result else { Issue.record("Same canonical root refused"); return }
            #expect(try firstStorage.loadAll().first { $0.id == original.id }?.name == "Retained draft")
            #expect(try secondStorage.loadAll().first { $0.id == original.id } == original)
            return
        }
        guard case .failure(let failure) = result else { Issue.record("Different store authorized stale editor"); return }
        #expect(failure.isSnapshotConflict)
        #expect(failure.reason.contains("folder changed"))
        #expect(editor.isEditing)
        #expect(editor.editingTemplate.name == "Retained draft")
        #expect(try tracked.map { try Data(contentsOf: $0) } == before)
        editor.editingTemplate.shortcutSlot = nil
        guard case .success(let copy) = await editor.saveEditingTemplateAsNew() else {
            Issue.record("Explicit new copy failed"); return
        }
        #expect(copy.id != original.id)
        #expect(try secondStorage.loadAll().contains(copy))
        #expect(try !firstStorage.loadAll().contains(copy))
        #expect(try tracked.map { try Data(contentsOf: $0) } == before)
    }

    @Test("Existing editor saves refuse stale snapshots before shortcut writes and retain recovery",
          arguments: ["changed", "removed", "corrupt", "duplicate", "unchanged"])
    @MainActor
    func editorSnapshotConflict(state: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = DevelopTemplateStorageService(directoryURL: root)
        let original = DevelopTemplate(name: "Original")
        let peer = DevelopTemplate(name: "Shortcut owner", shortcutSlot: 2)
        try storage.save(original)
        try storage.save(peer)
        let source = root.appendingPathComponent("\(original.id.uuidString).json")
        let peerURL = root.appendingPathComponent("\(peer.id.uuidString).json")
        let peerBytes = try Data(contentsOf: peerURL)
        let editor = DevelopTemplateViewModel(storage: storage)
        await withCheckedContinuation { continuation in
            editor.loadTemplates { _ in continuation.resume() }
        }
        editor.startEditing(original)
        editor.editingTemplate.name = "My draft"
        editor.editingTemplate.shortcutSlot = 2
        switch state {
        case "changed":
            var changed = original
            changed.name = "Newer peer edit"
            try storage.save(changed)
        case "removed": try FileManager.default.removeItem(at: source)
        case "corrupt": try Data("broken JSON".utf8).write(to: source)
        case "duplicate":
            try Data(contentsOf: source).write(to: root.appendingPathComponent("duplicate.json"))
        default: break
        }
        let before = try? Data(contentsOf: source)
        let result = await editor.saveEditingTemplate()
        if state == "unchanged" {
            guard case .success = result else { Issue.record("Unchanged baseline refused"); return }
            #expect(!editor.isEditing)
            #expect(try storage.loadAll().first { $0.id == original.id }?.name == "My draft")
            #expect(try storage.loadAll().first { $0.id == peer.id }?.shortcutSlot == nil)
            return
        }
        guard case .failure = result else { Issue.record("Stale editor saved"); return }
        #expect(editor.isEditing)
        #expect(editor.editingTemplate.name == "My draft")
        #expect(editor.saveError?.reason.contains("changed or is no longer available") == true)
        #expect((try? Data(contentsOf: source)) == before)
        #expect(try Data(contentsOf: peerURL) == peerBytes)

        // An inventory reload must not silently bless the open editor's stale draft.
        await withCheckedContinuation { continuation in
            editor.loadTemplates { _ in continuation.resume() }
        }
        guard case .failure = await editor.saveEditingTemplate() else {
            Issue.record("Reload authorized a stale editor"); return
        }
        #expect((try? Data(contentsOf: source)) == before)
        #expect(try Data(contentsOf: peerURL) == peerBytes)
        editor.editingTemplate.shortcutSlot = nil
        guard case .success(let copy) = await editor.saveEditingTemplateAsNew() else {
            Issue.record("Save as New failed"); return
        }
        #expect(copy.id != original.id)
        #expect(copy.name == "My draft")
        #expect(!editor.isEditing)
        #expect((try? Data(contentsOf: source)) == before)
        #expect(try Data(contentsOf: peerURL) == peerBytes)
        #expect(try storage.loadAll().contains { $0.id == copy.id })
    }

    @Test("Develop template CRUD refuses a process owner and releases admission after retry",
          arguments: ["load", "save", "delete", "export"])
    func processReservationForCRUD(operation: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("DevelopTemplates")
        let recovery = root.appendingPathComponent("recovered.json")
        let storage = DevelopTemplateStorageService(directoryURL: folder, trashAccess: .init(moveItem: {
            try FileManager.default.moveItem(at: $0, to: recovery)
        }))
        let original = DevelopTemplate(name: "Original", shortcutSlot: 1)
        let replacement = DevelopTemplate(name: "Replacement", shortcutSlot: 1)
        try storage.save(original)
        let source = folder.appendingPathComponent("\(original.id.uuidString).json")
        let before = try Data(contentsOf: source)
        let exported = root.appendingPathComponent("export.json")
        let sentinel = Data("Previous export".utf8)
        try sentinel.write(to: exported)
        let inventoryReader = TemplateCRUDService(access: .storage(storage))
        guard case .loaded(let loadedInventory) = try await inventoryReader.load(requestID: UUID()) else {
            Issue.record("Expected original inventory"); return
        }
        let originalAuthority = try #require(loadedInventory.authorities[original.id])
        let owner = try MCPProcessReservation.acquireFolder(folder)
        defer { owner.release() }
        let service = TemplateCRUDService(access: .storage(storage))
        let run: @Sendable () async throws -> Void = {
            switch operation {
            case "load": _ = try await service.load(requestID: UUID())
            case "save": _ = try await service.save(replacement, requestID: UUID())
            case "delete": _ = try await service.delete(original, expectedAuthority: originalAuthority, requestID: UUID())
            default: _ = try await service.exportAll(to: exported, requestID: UUID())
            }
        }
        do {
            try await run()
            Issue.record("Busy Develop template transaction was admitted")
        } catch let error as MCPProcessReservationError {
            guard case .busy = error else { throw error }
        }
        #expect(try Data(contentsOf: source) == before)
        #expect(try Data(contentsOf: exported) == sentinel)
        #expect(!FileManager.default.fileExists(atPath: recovery.path))
        owner.release()
        try await run()
        switch operation {
        case "save":
            let inventory = try storage.loadAll()
            #expect(inventory.first(where: { $0.id == original.id })?.shortcutSlot == nil)
            #expect(inventory.first(where: { $0.id == replacement.id })?.shortcutSlot == 1)
        case "delete":
            #expect(try storage.loadAll().isEmpty)
            #expect(try Data(contentsOf: recovery) == before)
        case "export":
            #expect(try storage.loadBundle(from: exported).templates.map(\.id) == [original.id])
        default: #expect(try Data(contentsOf: source) == before)
        }
        let released = try MCPProcessReservation.acquireFolder(folder)
        released.release()
    }

    @Test("Develop services serialize complete shortcut transactions across instances")
    @MainActor
    func sharedRootShortcutTransactions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = DevelopTemplateStorageService(directoryURL: root)
        let key = SafePathComponent.resolvingExistingSymlinks(in: root)
        let gate = TemplateRootAdmissionGate()
        let owner = Task {
            await StorageTransactionAdmission.shared.withAccess(to: [key]) { await gate.hold() }
        }
        defer { Task { await gate.open() } }
        try await gate.waitUntilEntered()
        let first = DevelopTemplate(name: "First", shortcutSlot: 1)
        let second = DevelopTemplate(name: "Second", shortcutSlot: 1)
        let firstService = TemplateCRUDService<DevelopTemplate>(access: .storage(storage))
        let secondService = TemplateCRUDService<DevelopTemplate>(access: .storage(storage))
        let firstTask = Task { try await firstService.save(first, requestID: UUID()) }
        try await waitForTemplateAdmission(key, count: 1)
        let secondTask = Task { try await secondService.save(second, requestID: UUID()) }
        try await waitForTemplateAdmission(key, count: 2)
        await gate.open()
        await owner.value
        _ = try await firstTask.value
        guard case .committed(let commit) = try await secondTask.value else {
            Issue.record("Expected the complete second Develop transaction")
            return
        }
        #expect(commit.durableTemplateIDs == [first.id, second.id])
        let templates = try storage.loadAll()
        #expect(templates.first(where: { $0.id == first.id })?.shortcutSlot == nil)
        #expect(templates.first(where: { $0.id == second.id })?.shortcutSlot == 1)
    }

    @MainActor
    @Test("Develop deletion preserves exact bytes and failed trash preserves the template")
    func recoverableDeletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("DevelopTemplates")
        let template = DevelopTemplate(name: "Recover Develop")
        let failingStorage = DevelopTemplateStorageService(directoryURL: folder, trashAccess: .init(moveItem: { _ in
            throw CocoaError(.fileWriteNoPermission)
        }))
        try failingStorage.save(template)
        let source = folder.appendingPathComponent("\(template.id.uuidString).json")
        let bytes = try Data(contentsOf: source)
        #expect(throws: (any Error).self) { try failingStorage.delete(template) }
        #expect(try Data(contentsOf: source) == bytes)
        #expect(try failingStorage.loadAll().map(\.id) == [template.id])
        let viewModel = DevelopTemplateViewModel(storage: failingStorage)
        await withCheckedContinuation { continuation in
            viewModel.loadTemplates { _ in continuation.resume() }
        }
        viewModel.deleteTemplate(template)
        let deadline = ContinuousClock.now + .seconds(30)
        while viewModel.errorMessage == nil {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for Develop trash failure")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(viewModel.templates.map(\.id) == [template.id])

        let recovered = root.appendingPathComponent("trashed.json")
        let storage = DevelopTemplateStorageService(directoryURL: folder, trashAccess: .init(moveItem: {
            try FileManager.default.moveItem(at: $0, to: recovered)
        }))
        try storage.delete(template)
        #expect(try Data(contentsOf: recovered) == bytes)
        #expect(try storage.loadAll().isEmpty)
        try storage.delete(template)

        // A file restored from Trash becomes available on the next inventory refresh.
        try FileManager.default.moveItem(at: recovered, to: source)
        #expect(try storage.loadAll().map(\.id) == [template.id])
        #expect(try storage.loadAll().first?.name == template.name)
        #expect(try Data(contentsOf: source) == bytes)
    }

    @Test("Creation strips image-specific decoder state")
    func stripsImageSpecificState() {
        var settings = CameraRawSettings()
        settings.exposure2012 = 1.25
        settings.sharpness = 50
        settings.clarity2012 = 24
        settings.dehaze = 19
        settings.asShotNeutralTemperature = 5_400
        settings.asShotNeutralTint = 8
        settings.sourceHasHDRHeadroom = true
        settings.unparsedMaskCorrections = [
            PreservedMaskCorrection(fields: ["crs:Unknown": .string("image-bound")])
        ]

        let template = DevelopTemplate(name: "Bright", settings: settings)

        #expect(template.settings.exposure2012 == 1.25)
        #expect(template.settings.sharpness == 50)
        #expect(template.settings.clarity2012 == 24)
        #expect(template.settings.dehaze == 19)
        #expect(template.settings.asShotNeutralTemperature == nil)
        #expect(template.settings.asShotNeutralTint == nil)
        #expect(template.settings.sourceHasHDRHeadroom == nil)
        #expect(template.settings.unparsedMaskCorrections == nil)
    }

    @Test("Application preserves target state and gives layers fresh identities")
    func applicationPreparesIndependentSettings() {
        var mask = MaskAdjustment()
        mask.id = UUID()
        mask.exposure = 0.75
        var watermark = WatermarkLayer(libraryAssetID: UUID())
        watermark.id = UUID()

        var source = CameraRawSettings()
        source.exposure2012 = 1
        source.localAdjustments = [mask]
        source.watermarkLayers = [watermark]
        source.layerOrder = [.mask(mask.id), .global, .watermark(watermark.id)]
        let template = DevelopTemplate(name: "Layered", settings: source)

        let preserved = PreservedMaskCorrection(fields: ["crs:Unknown": .string("keep")])
        var target = CameraRawSettings()
        target.asShotNeutralTemperature = 6_100
        target.asShotNeutralTint = -4
        target.sourceHasHDRHeadroom = true
        target.unparsedMaskCorrections = [preserved]

        let applied = template.settingsForApplication(preserving: target)
        let newMaskID = applied.localAdjustments?.first?.id
        let newWatermarkID = applied.watermarkLayers?.first?.id

        #expect(newMaskID != nil && newMaskID != mask.id)
        #expect(newWatermarkID != nil && newWatermarkID != watermark.id)
        #expect(applied.layerOrder == [
            newMaskID.map(LayerRef.mask),
            .global,
            newWatermarkID.map(LayerRef.watermark),
        ].compactMap { $0 })
        #expect(applied.asShotNeutralTemperature == 6_100)
        #expect(applied.asShotNeutralTint == -4)
        #expect(applied.sourceHasHDRHeadroom == true)
        #expect(applied.unparsedMaskCorrections == [preserved])
    }

    @Test("Develop template JSON round-trips shortcut and settings")
    func codableRoundTrip() throws {
        var settings = CameraRawSettings()
        settings.contrast2012 = 20
        settings.crop = CameraRawCrop(top: 0.1, left: 0.2, bottom: 0.9, right: 0.8, angle: 0, hasCrop: true)
        let original = DevelopTemplate(name: "Punch", settings: settings, shortcutSlot: 3)

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(DevelopTemplate.self, from: data)

        #expect(decoded == original)
        #expect(decoded.summary == "Global • Crop")
    }

    @Test("Excluded crop preserves the destination crop")
    func excludedCropPreservesDestination() {
        let sourceCrop = CameraRawCrop(top: 0.1, left: 0.2, bottom: 0.9, right: 0.8, angle: 3, hasCrop: true)
        let targetCrop = CameraRawCrop(top: 0.2, left: 0.1, bottom: 0.8, right: 0.9, angle: -2, hasCrop: true)
        var source = CameraRawSettings()
        source.exposure2012 = 0.5
        source.crop = sourceCrop
        var target = CameraRawSettings()
        target.crop = targetCrop

        let withoutCrop = DevelopTemplate(name: "No Crop", settings: source, includesCrop: false)
        let withCrop = DevelopTemplate(name: "With Crop", settings: source, includesCrop: true)

        #expect(withoutCrop.settingsForApplication(preserving: target).crop == targetCrop)
        #expect(withCrop.settingsForApplication(preserving: target).crop == sourceCrop)
        #expect(withoutCrop.summary == "Global")
        #expect(withCrop.summary == "Global • Crop")
    }

    @Test("Creating a develop template through DevelopTemplateViewModel excludes crop by default")
    @MainActor
    func createTemplateExcludesCropByDefault() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("apa-dev-template-default-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let storage = DevelopTemplateStorageService(directoryURL: directory)
        let viewModel = DevelopTemplateViewModel(storage: storage)
        var settings = CameraRawSettings(exposure2012: 0.4)
        settings.crop = CameraRawCrop(top: 0.1, left: 0.1, bottom: 0.9, right: 0.9, angle: 0, hasCrop: true)

        let result = await viewModel.createTemplate(from: settings, name: "Default Crop Off")
        let saved = try result.get()
        #expect(!saved.includesCrop)
    }

    @Test("Develop templates export, preview, and import bundles cleanly while rejecting metadata bundles")
    func developTemplateBundleExportAndImport() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("apa-dev-bundle-\(UUID().uuidString)")
        let sourceDir = root.appendingPathComponent("source")
        let destDir = root.appendingPathComponent("dest")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sourceStorage = DevelopTemplateStorageService(directoryURL: sourceDir)
        let destStorage = DevelopTemplateStorageService(directoryURL: destDir)

        let existing = DevelopTemplate(name: "Existing", settings: CameraRawSettings(exposure2012: 0.3), includesCrop: false)
        let added = DevelopTemplate(name: "Added", settings: CameraRawSettings(contrast2012: 20), shortcutSlot: 2, includesCrop: false)
        try sourceStorage.save(existing)
        try sourceStorage.save(added)
        try destStorage.save(existing)

        let bundleURL = root.appendingPathComponent("AagedalDevelopTemplates.json")
        let exportedCount = try sourceStorage.exportAll(to: bundleURL)
        #expect(exportedCount == 2)

        let preview = try destStorage.previewImport(from: bundleURL)
        #expect(preview.bundle.templates.count == 2)
        #expect(preview.newCount == 1)
        #expect(preview.overwriteCount == 1)

        let imported = try destStorage.importBundle(preview.bundle)
        #expect(imported.added == 1)
        #expect(imported.overwritten == 1)
        let loaded = try destStorage.loadAll()
        #expect(loaded.map(\.name) == ["Added", "Existing"])
        #expect(loaded.first { $0.id == added.id }?.shortcutSlot == 2)

        // Importing a Metadata TemplateBundle into Develop storage fails clearly instead of
        // silently importing zero items.
        let metadataBundleURL = root.appendingPathComponent("MetadataBundle.json")
        let metadataEncoder = JSONEncoder()
        metadataEncoder.dateEncodingStrategy = .iso8601
        try metadataEncoder.encode(TemplateBundle(templates: [MetadataTemplate(name: "Caption")]))
            .write(to: metadataBundleURL)
        #expect(throws: Error.self) {
            _ = try destStorage.previewImport(from: metadataBundleURL)
        }
    }

    @Test("Templates saved before crop options continue to include crop")
    func legacyTemplatesIncludeCrop() throws {
        let legacy = LegacyDevelopTemplate(
            id: UUID(),
            name: "Legacy",
            settings: CameraRawSettings(),
            shortcutSlot: 4
        )

        let data = try JSONEncoder().encode(legacy)
        let decoded = try JSONDecoder().decode(DevelopTemplate.self, from: data)

        #expect(decoded.includesCrop)
    }

    @Test("A RAW template's Kelvin white balance never lands on a JPEG, and vice versa")
    func templateWhiteBalanceMatchesTargetForm() {
        var rawSource = CameraRawSettings()
        rawSource.whiteBalance = "Custom"
        rawSource.temperature = 5_200
        rawSource.tint = 12
        rawSource.exposure2012 = 0.5
        let rawTemplate = DevelopTemplate(name: "RAW look", settings: rawSource)

        var jpeg = CameraRawSettings()
        jpeg.whiteBalance = "Custom"
        jpeg.incrementalTemperature = 10
        jpeg.incrementalTint = -4
        let onJPEG = rawTemplate.applicationResult(preserving: jpeg, targetUsesIncrementalWhiteBalance: true).settings
        #expect(onJPEG.temperature == nil)
        #expect(onJPEG.tint == nil)
        #expect(onJPEG.incrementalTemperature == 10)
        #expect(onJPEG.incrementalTint == -4)
        #expect(onJPEG.whiteBalance == "Custom")
        #expect(onJPEG.exposure2012 == 0.5)

        // On a RAW target the RAW template's Kelvin still applies.
        let onRAW = rawTemplate.applicationResult(preserving: CameraRawSettings(), targetUsesIncrementalWhiteBalance: false).settings
        #expect(onRAW.temperature == 5_200)
        #expect(onRAW.tint == 12)

        var jpegSource = CameraRawSettings()
        jpegSource.whiteBalance = "Custom"
        jpegSource.incrementalTemperature = 20
        jpegSource.incrementalTint = 5
        let jpegTemplate = DevelopTemplate(name: "JPEG look", settings: jpegSource)
        var raw = CameraRawSettings()
        raw.whiteBalance = "As Shot"
        let jpegOnRAW = jpegTemplate.applicationResult(preserving: raw, targetUsesIncrementalWhiteBalance: false).settings
        #expect(jpegOnRAW.incrementalTemperature == nil)
        #expect(jpegOnRAW.incrementalTint == nil)
        #expect(jpegOnRAW.whiteBalance == "As Shot")
    }

    @Test("A tone-only template keeps the target's layers but resets the groups it stores")
    func toneOnlyTemplateKeepsTargetLayers() {
        var source = CameraRawSettings()
        source.exposure2012 = 0.8
        source.contrast2012 = 15
        let template = DevelopTemplate(name: "Tone", settings: source)

        var faceBlur = MaskAdjustment(name: "Face", anonymizer: AnonymizerSettings(amount: 80, blackOut: nil))
        faceBlur.geometry.centerX = 0.3
        let watermark = WatermarkLayer(libraryAssetID: UUID())
        let preserved = PreservedMaskCorrection(fields: ["crs:Unknown": .string("acr-only")])
        var target = CameraRawSettings(exposure2012: -1)
        target.localAdjustments = [faceBlur]
        target.watermarkLayers = [watermark]
        target.layerOrder = [.global, .mask(faceBlur.id), .watermark(watermark.id)]
        target.anonymizer = AnonymizerSettings(amount: 40, blackOut: nil)
        target.hslAdjustments = HSLAdjustments(red: HSLColorAdjustment(saturation: 20))
        target.unparsedMaskCorrections = [preserved]

        let result = template.applicationResult(preserving: target)

        #expect(result.settings.exposure2012 == 0.8)
        #expect(result.settings.contrast2012 == 15)
        #expect(result.settings.localAdjustments == [faceBlur])
        #expect(result.settings.watermarkLayers == [watermark])
        #expect(result.settings.layerOrder == target.layerOrder)
        // Privacy: a template never turns the target's global Anonymizer off.
        #expect(result.settings.anonymizer == target.anonymizer)
        // The template stores the complete look: its neutral HSL overrides the target's.
        #expect(result.settings.hslAdjustments == nil)
        #expect(result.settings.unparsedMaskCorrections == [preserved])
        #expect(result.skippedLayerCount == 0)
    }

    @Test("Switching template A to B leaves none of A's tone curve or HSL behind")
    func templateSwitchResetsCurveAndHSL() {
        var lookA = CameraRawSettings(exposure2012: 0.5)
        lookA.toneCurve = ToneCurve(
            master: [ToneCurvePoint(x: 0, y: 0.1), ToneCurvePoint(x: 1, y: 0.9)],
            red: nil, green: nil, blue: nil
        )
        lookA.hslAdjustments = HSLAdjustments(blue: HSLColorAdjustment(saturation: -40))
        lookA.filmEmulation = FilmEmulationSettings(grain: 30)
        var lookB = CameraRawSettings(exposure2012: -0.3)
        lookB.contrast2012 = 10
        let templateA = DevelopTemplate(name: "A", settings: lookA)
        let templateB = DevelopTemplate(name: "B", settings: lookB)

        let afterA = templateA.settingsForApplication(preserving: CameraRawSettings())
        #expect(afterA.toneCurve == lookA.toneCurve)
        #expect(afterA.hslAdjustments == lookA.hslAdjustments)

        let afterB = templateB.settingsForApplication(preserving: afterA)
        #expect(afterB.exposure2012 == -0.3)
        #expect(afterB.contrast2012 == 10)
        #expect(afterB.toneCurve == nil)
        #expect(afterB.hslAdjustments == nil)
        #expect(afterB.filmEmulation == nil)
    }

    @Test("A template turns the global Anonymizer on or stronger, never off or weaker")
    func templateNeverWeakensAnonymizer() {
        var strong = CameraRawSettings()
        strong.anonymizer = AnonymizerSettings(amount: 80, blackOut: nil)
        let neutral = DevelopTemplate(name: "Neutral", settings: CameraRawSettings(exposure2012: 0.1))
        #expect(neutral.settingsForApplication(preserving: strong).anonymizer == strong.anonymizer)

        var weakLook = CameraRawSettings()
        weakLook.anonymizer = AnonymizerSettings(amount: 20, blackOut: true)
        let weak = DevelopTemplate(name: "Weak", settings: weakLook)
        #expect(weak.settingsForApplication(preserving: strong).anonymizer
            == AnonymizerSettings(amount: 80, blackOut: true))
        #expect(weak.settingsForApplication(preserving: CameraRawSettings()).anonymizer == weakLook.anonymizer)
    }

    @Test("A template's masks are appended after the target's, keeping the target's chain")
    func templateMasksAppendToTargetMasks() throws {
        var templateMask = MaskAdjustment(name: "Vignette", exposure: -0.4)
        templateMask.geometry.radiusX = 0.4
        var source = CameraRawSettings()
        source.localAdjustments = [templateMask]
        source.layerOrder = [.mask(templateMask.id), .global]
        let template = DevelopTemplate(name: "Look", settings: source)

        var faceBlur = MaskAdjustment(name: "Face", anonymizer: AnonymizerSettings(amount: nil, blackOut: true))
        faceBlur.geometry.centerY = 0.2
        var target = CameraRawSettings()
        target.localAdjustments = [faceBlur]
        target.layerOrder = [.mask(faceBlur.id), .global]

        let applied = template.settingsForApplication(preserving: target)
        let masks = try #require(applied.localAdjustments)
        #expect(masks.count == 2)
        #expect(masks[0] == faceBlur)
        #expect(masks[1].id != templateMask.id)
        #expect(masks[1].exposure == -0.4)
        // The target's Global position stays; the template's mask is appended after it.
        #expect(applied.layerOrder == [.mask(faceBlur.id), .global, .mask(masks[1].id)])

        // Applying the same template again doesn't stack a duplicate.
        let reapplied = template.settingsForApplication(preserving: applied)
        #expect(reapplied.localAdjustments?.count == 2)
    }

    @Test("Template layers stop at the layer limit without dropping the target's masks")
    func templateRespectsLayerLimit() {
        var targetMasks: [MaskAdjustment] = []
        for index in 0..<(DevelopLayerLimits.maxEnabledMasks - 1) {
            var mask = MaskAdjustment(name: "Own \(index)", exposure: 0.1)
            mask.geometry.centerX = 0.1 + Double(index) * 0.05
            targetMasks.append(mask)
        }
        var target = CameraRawSettings()
        target.localAdjustments = targetMasks

        var first = MaskAdjustment(name: "A", exposure: 0.5)
        first.geometry.centerY = 0.9
        var second = MaskAdjustment(name: "B", exposure: 0.6)
        second.geometry.centerY = 0.8
        var source = CameraRawSettings()
        source.localAdjustments = [first, second]
        let template = DevelopTemplate(name: "Two masks", settings: source)

        let result = template.applicationResult(preserving: target)
        #expect(result.settings.localAdjustments?.count == DevelopLayerLimits.maxEnabledMasks)
        #expect(Array(result.settings.localAdjustments?.prefix(targetMasks.count) ?? []) == targetMasks)
        #expect(result.skippedMasks == 1)
        #expect(result.skippedLayersMessage != nil)
    }

    @Test("failed editor saves keep the develop draft open and allow saving a new copy")
    @MainActor
    func failedEditorSaveKeepsDevelopDraftAndSavesCopy() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevelopTemplateSaveTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storageLocation = root.appendingPathComponent("templates")

        var settings = CameraRawSettings()
        settings.exposure2012 = 1.5
        let original = DevelopTemplate(name: "Original", settings: settings)
        let viewModel = DevelopTemplateViewModel(
            storage: DevelopTemplateStorageService(directoryURL: storageLocation)
        )
        try DevelopTemplateStorageService(directoryURL: storageLocation).save(original)
        await withCheckedContinuation { continuation in
            viewModel.loadTemplates { _ in continuation.resume() }
        }
        viewModel.startEditing(original)
        try FileManager.default.removeItem(at: storageLocation)
        try Data("blocks directory creation".utf8).write(to: storageLocation)
        viewModel.editingTemplate.name = "Edited develop draft"

        let failedResult = await viewModel.saveEditingTemplate()

        guard case let .failure(failure) = failedResult else {
            Issue.record("Expected the injected storage failure")
            return
        }
        #expect(failure.templateKind == .develop)
        #expect(viewModel.saveError == failure)
        #expect(viewModel.isEditing)
        #expect(viewModel.isEditingExistingTemplate)
        #expect(viewModel.editingTemplate.id == original.id)
        #expect(viewModel.editingTemplate.name == "Edited develop draft")
        #expect(viewModel.editingTemplate.settings.exposure2012 == 1.5)

        try FileManager.default.removeItem(at: storageLocation)
        try FileManager.default.createDirectory(at: storageLocation, withIntermediateDirectories: false)

        let saveAsResult = await viewModel.saveEditingTemplateAsNew()

        guard case let .success(saved) = saveAsResult else {
            Issue.record("Expected Save as New to succeed after restoring writable storage")
            return
        }
        #expect(saved.id != original.id)
        #expect(viewModel.editingTemplate.id == saved.id)
        #expect(!viewModel.isEditing)
        #expect(viewModel.saveError == nil)
        #expect(try DevelopTemplateStorageService(directoryURL: storageLocation).loadAll() == [saved])
    }

    @MainActor
    @Test("Develop template CRUD runs storage away from MainActor and returns refreshed values")
    func developTemplateCRUDRunsOffMainActor() async throws {
        let probe = DevelopTemplateCRUDProbe()
        let service = TemplateCRUDService(access: probe.access)
        var settings = CameraRawSettings()
        settings.exposure2012 = 0.75
        let template = DevelopTemplate(name: "Bright", settings: settings, shortcutSlot: 2)
        let requestID = UUID()

        let result = try await service.save(template, requestID: requestID)

        guard case .committed(let commit) = result else {
            Issue.record("Expected a durable Develop template save")
            return
        }
        #expect(commit.requestID == requestID)
        #expect(commit.requestedTemplateCommitted)
        #expect(commit.refreshedTemplates == [template])
        #expect(commit.durableTemplateIDs == [template.id])
        #expect(!probe.observedMainThreadStorage)
        #expect(probe.maximumConcurrentOperations == 1)
    }

    @Test("TemplateBundle rejects develop bundles including empty ones")
    func metadataBundleRejectsDevelopKind() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let nonEmptyDevelop = DevelopTemplateBundle(templates: [
            DevelopTemplate(name: "Warm", settings: CameraRawSettings(exposure2012: 0.4))
        ])
        let nonEmptyData = try encoder.encode(nonEmptyDevelop)
        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(TemplateBundle.self, from: nonEmptyData)
        }

        let emptyDevelop = DevelopTemplateBundle(templates: [])
        let emptyData = try encoder.encode(emptyDevelop)
        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(TemplateBundle.self, from: emptyData)
        }

        // Metadata bundles without a kind field or with kind == "metadata" still decode.
        let metadataJSON = Data("""
        {
          "schemaVersion": 1,
          "kind": "metadata",
          "exportedAt": "2026-01-01T00:00:00Z",
          "templates": []
        }
        """.utf8)
        let decoded = try decoder.decode(TemplateBundle.self, from: metadataJSON)
        #expect(decoded.templates.isEmpty)
    }

    @Test("Importing bundles clears conflicting shortcut slots against existing and earlier templates")
    func bundleImportClearsConflictingShortcutSlots() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("apa-slot-dedup-\(UUID().uuidString)")
        let devDir = root.appendingPathComponent("develop")
        let metaDir = root.appendingPathComponent("metadata")
        try FileManager.default.createDirectory(at: devDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Develop storage: existing owns slot 1, overwritten owns slot 4 (keeps it),
        // incomingA collides with existing on slot 1 (cleared), incomingB claims slot 2,
        // incomingC collides with earlier incomingB on slot 2 (cleared).
        let devStorage = DevelopTemplateStorageService(directoryURL: devDir)
        let existingDev = DevelopTemplate(name: "Existing", shortcutSlot: 1)
        let overwrittenDev = DevelopTemplate(name: "Overwrite Me", shortcutSlot: 4)
        try devStorage.save(existingDev)
        try devStorage.save(overwrittenDev)

        var updatedOverwrite = overwrittenDev
        updatedOverwrite.name = "Overwritten"
        let incomingA = DevelopTemplate(name: "Incoming A", shortcutSlot: 1)
        let incomingB = DevelopTemplate(name: "Incoming B", shortcutSlot: 2)
        let incomingC = DevelopTemplate(name: "Incoming C", shortcutSlot: 2)

        let devBundle = DevelopTemplateBundle(templates: [
            updatedOverwrite, incomingA, incomingB, incomingC
        ])
        let devResult = try devStorage.importBundle(devBundle)
        #expect(devResult.added == 3)
        #expect(devResult.overwritten == 1)

        let loadedDev = Dictionary(uniqueKeysWithValues: try devStorage.loadAll().map { ($0.id, $0) })
        #expect(loadedDev[existingDev.id]?.shortcutSlot == 1)
        #expect(loadedDev[overwrittenDev.id]?.shortcutSlot == 4)
        #expect(loadedDev[incomingA.id]?.shortcutSlot == nil)
        #expect(loadedDev[incomingB.id]?.shortcutSlot == 2)
        #expect(loadedDev[incomingC.id]?.shortcutSlot == nil)

        // Metadata storage: same deduplication guarantees.
        let metaStorage = TemplateStorageService(directoryURL: metaDir)
        let existingMeta = MetadataTemplate(name: "Existing Meta", shortcutSlot: 3)
        try metaStorage.save(existingMeta)
        let metaCollision = MetadataTemplate(name: "Meta Collision", shortcutSlot: 3)
        let metaFirst = MetadataTemplate(name: "Meta First", shortcutSlot: 5)
        let metaSecond = MetadataTemplate(name: "Meta Second", shortcutSlot: 5)

        let metaBundle = TemplateBundle(templates: [metaCollision, metaFirst, metaSecond])
        _ = try metaStorage.importBundle(metaBundle)
        let loadedMeta = Dictionary(uniqueKeysWithValues: try metaStorage.loadAll().map { ($0.id, $0) })
        #expect(loadedMeta[existingMeta.id]?.shortcutSlot == 3)
        #expect(loadedMeta[metaCollision.id]?.shortcutSlot == nil)
        #expect(loadedMeta[metaFirst.id]?.shortcutSlot == 5)
        #expect(loadedMeta[metaSecond.id]?.shortcutSlot == nil)
    }

    @Test("TemplateCRUDAccess<DevelopTemplate>.exportAll writes a DevelopTemplateBundle loadable by loadBundle")
    func crudAccessExportAllWritesValidDevelopBundle() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("apa-dev-crud-export-\(UUID().uuidString)")
        let storeDir = root.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storage = DevelopTemplateStorageService(directoryURL: storeDir)
        let saved = DevelopTemplate(
            name: "Contrast Boost",
            settings: CameraRawSettings(contrast2012: 25),
            shortcutSlot: 3,
            includesCrop: false
        )
        try storage.save(saved)

        let destination = root.appendingPathComponent("exported-develop.json")
        let crud = TemplateCRUDService<DevelopTemplate>(access: .storage(storage))
        guard case .exported(let commit) = try await crud.exportAll(to: destination, requestID: UUID()) else {
            Issue.record("Expected exported commit")
            return
        }
        #expect(commit.exportedTemplateCount == 1)

        let loadedBundle = try storage.loadBundle(from: destination)
        #expect(loadedBundle.kind == DevelopTemplateBundle.expectedKind)
        #expect(loadedBundle.templates == [saved])
    }

    @Test("Partial failure during DevelopTemplateViewModel.commitPendingImport reloads saved templates and reports count")
    @MainActor
    func partialImportFailureReloadsTemplatesAndReportsCount() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("apa-dev-partial-import-\(UUID().uuidString)")
        let storeDir = root.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storage = DevelopTemplateStorageService(directoryURL: storeDir)
        let good = DevelopTemplate(name: "Good Import", settings: CameraRawSettings(exposure2012: 0.5))
        let blocked = DevelopTemplate(name: "Blocked Overwrite", settings: CameraRawSettings(contrast2012: 15))
        // Place unreadable JSON at `blocked`'s path so saving `blocked` fails after `good` succeeds.
        let blockedFile = storeDir.appendingPathComponent("\(blocked.id.uuidString).json")
        try Data("not valid json".utf8).write(to: blockedFile)

        let bundle = DevelopTemplateBundle(templates: [good, blocked])
        let viewModel = DevelopTemplateViewModel(storage: storage)
        viewModel.pendingImportPreview = DevelopTemplateImportPreview(
            source: root.appendingPathComponent("bundle.json"),
            bundle: bundle,
            newCount: 2,
            overwriteCount: 0
        )

        viewModel.commitPendingImport()

        let deadline = ContinuousClock.now + .seconds(10)
        while viewModel.errorMessage == nil {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for partial develop import error")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(viewModel.errorMessage?.contains("1 template was already imported.") == true)
        #expect(viewModel.templates.contains { $0.id == good.id })
    }
}

private struct LegacyDevelopTemplate: Codable {
    let id: UUID
    let name: String
    let settings: CameraRawSettings
    let shortcutSlot: Int?
}

nonisolated private final class DevelopTemplateCRUDProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var inventory: [DevelopTemplate] = []
    private var sawMainThread = false
    private var activeOperations = 0
    private var maximumActiveOperations = 0

    var access: TemplateCRUDAccess<DevelopTemplate> {
        TemplateCRUDAccess(
            loadAll: { [self] in operation { inventory } },
            save: { [self] template in
                operation {
                    if let index = inventory.firstIndex(where: { $0.id == template.id }) {
                        inventory[index] = template
                    } else {
                        inventory.append(template)
                    }
                }
            },
            delete: { [self] template in
                operation { inventory.removeAll { $0.id == template.id } }
            },
            exportAll: { [self] _ in operation { inventory.count } },
            shortcutSlot: { $0.shortcutSlot },
            clearingShortcutSlot: {
                var copy = $0
                copy.shortcutSlot = nil
                return copy
            },
            sorted: { $0.sorted { $0.name < $1.name } }
        )
    }

    private func operation<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        sawMainThread = sawMainThread || Thread.isMainThread
        activeOperations += 1
        maximumActiveOperations = max(maximumActiveOperations, activeOperations)
        defer {
            activeOperations -= 1
            lock.unlock()
        }
        return try body()
    }

    var observedMainThreadStorage: Bool { lock.withLock { sawMainThread } }
    var maximumConcurrentOperations: Int { lock.withLock { maximumActiveOperations } }
}

@Suite("Template command routing")
struct TemplateCommandRoutingTests {
    @Test("Only the edit workspace routes shared shortcuts to develop templates")
    func routeByMainViewMode() {
        #expect(MainViewMode.editing.templateCommandTarget == .develop)
        #expect(MainViewMode.browser.templateCommandTarget == .metadata)
        #expect(MainViewMode.metadataReview.templateCommandTarget == .metadata)
        #expect(MainViewMode.imageAnalysis.templateCommandTarget == .metadata)
        #expect(MainViewMode.faceManagement.templateCommandTarget == .metadata)
    }
}
