import CoreGraphics
import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Analysis case")
struct AnalysisCaseTests {
    @Test("Counter sequences are independent by color and renumber after edits")
    func counterSequences() async throws {
        let fixture = try AnalysisFixture(contents: "counted source")
        defer { fixture.remove() }
        var analysisCase = AnalysisCase.create(for: try await SourceImageRevision.capture(at: fixture.fileURL))
        let first = AnalysisAnnotation(kind: .counter, geometry: .anchor(.init(x: 0.1, y: 0.2)))
        let second = AnalysisAnnotation(kind: .counter, geometry: .anchor(.init(x: 0.2, y: 0.2)))
        var red = AnalysisAnnotation(kind: .counter, geometry: .anchor(.init(x: 0.3, y: 0.2)))
        red.style.color = .palette(.red)
        analysisCase.setAnnotation(first)
        analysisCase.setAnnotation(second)
        analysisCase.setAnnotation(red)
        #expect(analysisCase.annotations.map(\.counterNumber) == [1, 2, 1])
        analysisCase.removeAnnotation(id: first.id)
        #expect(analysisCase.annotations.map(\.counterNumber) == [1, 1])
        red = try #require(analysisCase.annotations.last)
        red.style.color = .palette(.yellow)
        analysisCase.setAnnotation(red)
        #expect(analysisCase.annotations.map(\.counterNumber) == [1, 2])
        for copy in AnalysisAnnotationTransfer.copies(of: analysisCase.annotations) {
            analysisCase.setAnnotation(copy)
        }
        #expect(analysisCase.annotations.map(\.counterNumber) == [1, 2, 3, 4])
        try analysisCase.validateForPersistence()
        let decoded = try JSONDecoder().decode(AnalysisCase.self, from: JSONEncoder().encode(analysisCase))
        #expect(decoded == analysisCase)
    }

    @Test("Counter evidence follows undo and grouped visibility includes hidden markers")
    func counterEvidenceUndoAndVisibility() async throws {
        let fixture = try AnalysisFixture(contents: "counter workspace")
        defer { fixture.remove() }
        let model = AnalysisWorkspaceModel(analyzers: [])
        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }
        let first = AnalysisAnnotation(kind: .counter, geometry: .anchor(.init(x: 0.1, y: 0.2)))
        let second = AnalysisAnnotation(kind: .counter, geometry: .anchor(.init(x: 0.3, y: 0.2)))
        model.setAnnotation(first)
        model.setAnnotation(second)
        model.setPhotoAnnotationsVisible(ids: [first.id, second.id], isVisible: false)
        #expect(model.annotations.allSatisfy { !$0.isVisible })
        #expect(model.counterEvidence.first?.count == 2)
        model.undoPhotoAnnotation()
        #expect(model.annotations.allSatisfy { $0.isVisible })
        model.removeAnnotation(id: first.id)
        #expect(model.counterEvidence.first?.count == 1)
        #expect(model.annotations.first?.counterNumber == 1)
        model.undoPhotoAnnotation()
        #expect(model.annotations.map(\.counterNumber) == [1, 2])
        model.redoPhotoAnnotation()
        #expect(model.annotations.map(\.counterNumber) == [1])
        await model.flushPendingSaves()
    }

    @Test("A failed case save keeps the workspace and Retry Save persists the in-memory edit")
    func failedSaveKeepsWorkspaceAndRetries() async throws {
        let fixture = try AnalysisFixture(contents: "save failure workspace")
        defer { fixture.remove() }
        let model = AnalysisWorkspaceModel(analyzers: [])
        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()
        let revision = try #require(model.currentRevision)

        // Block the folder-local cases directory with a plain file so the next save fails
        // with an error that does not trigger the Application Support fallback.
        let casesDirectory = fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
        try blockAnalysisCasesDirectory(casesDirectory)

        let annotation = AnalysisAnnotation(
            kind: .label,
            geometry: .anchor(.init(x: 0.4, y: 0.4)),
            text: "Unsaved"
        )
        model.setAnnotation(annotation)
        await model.flushPendingSaves()

        #expect(model.saveError != nil)
        #expect(model.loadState == .ready)
        #expect(model.annotations.map(\.id) == [annotation.id])

        try FileManager.default.removeItem(at: casesDirectory)
        model.retryFailedSave()
        await model.flushPendingSaves()

        #expect(model.saveError == nil)
        #expect(model.loadState == .ready)
        #expect(model.annotations.map(\.id) == [annotation.id])
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        guard case .exact(let persisted) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("Retry Save must persist the in-memory case")
            return
        }
        #expect(persisted.annotations.map(\.id) == [annotation.id])
    }

    @Test("The banner's Discard drops the open photo's failed edits instead of saving them later")
    func bannerDiscardReloadsOpenPhoto() async throws {
        let fixture = try AnalysisFixture(contents: "banner discard workspace")
        defer { fixture.remove() }
        let model = AnalysisWorkspaceModel(analyzers: [])
        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()
        let revision = try #require(model.currentRevision)

        let casesDirectory = fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
        try blockAnalysisCasesDirectory(casesDirectory)
        let discarded = AnalysisAnnotation(
            kind: .label, geometry: .anchor(.init(x: 0.2, y: 0.2)), text: "Discarded"
        )
        model.setAnnotation(discarded)
        await model.flushPendingSaves()
        #expect(model.saveError != nil)

        try FileManager.default.removeItem(at: casesDirectory)
        model.discardFailedSaves()
        try await waitForAnalysisState { model.loadState == .ready }
        #expect(model.saveError == nil)
        #expect(model.annotations.isEmpty)

        let kept = AnalysisAnnotation(
            kind: .label, geometry: .anchor(.init(x: 0.6, y: 0.6)), text: "Kept"
        )
        model.setAnnotation(kept)
        await model.flushPendingSaves()
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        guard case .exact(let persisted) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("The new edit must persist after Discard")
            return
        }
        #expect(persisted.annotations.map(\.id) == [kept.id])
    }

    @Test("After a failed save, navigation and close wait for Retry Save, Discard, or Cancel")
    func failedSaveGatesNavigationAndClose() async throws {
        let fixture = try AnalysisFixture(contents: "gated first image")
        defer { fixture.remove() }
        let secondURL = fixture.directoryURL.appendingPathComponent("second.jpg")
        try Data("gated second image".utf8).write(to: secondURL)
        let model = AnalysisWorkspaceModel(analyzers: [])
        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()
        let revision = try #require(model.currentRevision)

        let casesDirectory = fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
        try blockAnalysisCasesDirectory(casesDirectory)
        let annotation = AnalysisAnnotation(
            kind: .label, geometry: .anchor(.init(x: 0.3, y: 0.3)), text: "Unsaved"
        )
        model.setAnnotation(annotation)
        await model.flushPendingSaves()
        #expect(model.saveError != nil)

        // Selecting another rail photo asks instead of reloading; Cancel keeps everything.
        model.requestOpenInCurrentWorkspace(ImageFile(url: secondURL))
        guard case .openImage(let target, _) = model.pendingUnsavedChangesExit else {
            Issue.record("Navigation after a failed save must ask first")
            return
        }
        #expect(target.url == secondURL)
        #expect(model.sourceURL == fixture.fileURL)
        model.dismissUnsavedChangesPrompt()
        #expect(model.pendingUnsavedChangesExit == nil)
        #expect(model.annotations.map(\.id) == [annotation.id])

        // Close asks too, and a retry that still fails keeps the workspace open.
        #expect(model.requestClose() == false)
        guard case .close = model.pendingUnsavedChangesExit else {
            Issue.record("Close after a failed save must ask first")
            return
        }
        #expect(await model.completeUnsavedChangesExit(.close, retryingSave: true) == false)
        #expect(model.saveError != nil)
        #expect(model.annotations.map(\.id) == [annotation.id])

        // A successful Retry Save persists the edit, then performs the navigation.
        try FileManager.default.removeItem(at: casesDirectory)
        model.requestOpen(ImageFile(url: secondURL))
        let exit = try #require(model.pendingUnsavedChangesExit)
        #expect(await model.completeUnsavedChangesExit(exit, retryingSave: true) == false)
        try await waitForAnalysisState { model.loadState == .ready }
        #expect(model.sourceURL == secondURL)
        #expect(model.saveError == nil)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        guard case .exact(let persisted) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("Retry Save must persist the edit before navigating")
            return
        }
        #expect(persisted.annotations.map(\.id) == [annotation.id])
        #expect(model.requestClose())
    }

    @Test("Discard Changes after a failed save closes without persisting the edit")
    func failedSaveDiscardCloses() async throws {
        let fixture = try AnalysisFixture(contents: "discard workspace")
        defer { fixture.remove() }
        let model = AnalysisWorkspaceModel(analyzers: [])
        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()
        let casesDirectory = fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
        try blockAnalysisCasesDirectory(casesDirectory)
        model.setAnnotation(AnalysisAnnotation(
            kind: .label, geometry: .anchor(.init(x: 0.5, y: 0.5)), text: "Discarded"
        ))
        await model.flushPendingSaves()
        #expect(model.requestClose() == false)

        #expect(await model.completeUnsavedChangesExit(.close, retryingSave: false))
        #expect(model.saveError == nil)
        #expect(model.pendingUnsavedChangesExit == nil)
    }

    @Test("Project export saving retries a failed save and reports whether disk is current")
    func savePendingChangesRetriesFailedSave() async throws {
        let fixture = try AnalysisFixture(contents: "export save workspace")
        defer { fixture.remove() }
        let model = AnalysisWorkspaceModel(analyzers: [])
        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }
        #expect(await model.savePendingChanges())
        let revision = try #require(model.currentRevision)

        let casesDirectory = fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
        try blockAnalysisCasesDirectory(casesDirectory)
        let annotation = AnalysisAnnotation(
            kind: .label, geometry: .anchor(.init(x: 0.2, y: 0.6)), text: "Export me"
        )
        model.setAnnotation(annotation)
        #expect(await model.savePendingChanges() == false)
        #expect(model.saveError != nil)

        try FileManager.default.removeItem(at: casesDirectory)
        #expect(await model.savePendingChanges())
        #expect(model.saveError == nil)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        guard case .exact(let persisted) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("Export must see the retried case on disk")
            return
        }
        #expect(persisted.annotations.map(\.id) == [annotation.id])
    }

    @Test("Switching photos waits for a pending read-only save instead of cancelling it")
    func switchingPhotosKeepsPendingFallbackSave() async throws {
        let fixture = try AnalysisFixture(contents: "pending fallback first")
        defer { fixture.remove() }
        let supportURL = fixture.directoryURL.appendingPathComponent("support", isDirectory: true)
        let secondURL = fixture.directoryURL.appendingPathComponent("second.jpg")
        try Data("pending fallback second".utf8).write(to: secondURL)
        let model = AnalysisWorkspaceModel(analyzers: [], repositoryFactory: { folderURL in
            try await AnalysisCaseRepository.open(
                sourceFolderURL: folderURL,
                applicationSupportURL: supportURL,
                sourceFolderIsWritable: false
            )
        })
        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()
        let revision = try #require(model.currentRevision)

        let annotation = AnalysisAnnotation(
            kind: .label, geometry: .anchor(.init(x: 0.4, y: 0.6)), text: "Last edit"
        )
        model.setAnnotation(annotation)
        model.open(ImageFile(url: secondURL))
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()

        #expect(model.saveError == nil)
        let repository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: supportURL,
            sourceFolderIsWritable: false
        )
        guard case .exact(let persisted) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("The first photo's case must still be on disk")
            return
        }
        #expect(persisted.annotations.map(\.id) == [annotation.id])
    }

    @Test("Saves are chained so the newest snapshot lands last and superseded ones are skipped")
    func chainedSavesLandNewestLast() async throws {
        let fixture = try AnalysisFixture(contents: "chained saves")
        defer { fixture.remove() }
        let supportURL = fixture.directoryURL.appendingPathComponent("support", isDirectory: true)
        let gate = AnalysisArmableSaveGate()
        defer { Task { await gate.open() } }
        let model = AnalysisWorkspaceModel(analyzers: [], repositoryFactory: { folderURL in
            try await AnalysisCaseRepository.open(
                sourceFolderURL: folderURL,
                applicationSupportURL: supportURL,
                sourceFolderIsWritable: false,
                didLoadFallbackIndexForWriting: { await gate.passIfArmed() }
            )
        })
        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()
        let revision = try #require(model.currentRevision)

        await gate.arm()
        let first = AnalysisAnnotation(kind: .label, geometry: .anchor(.init(x: 0.1, y: 0.1)), text: "1")
        let second = AnalysisAnnotation(kind: .label, geometry: .anchor(.init(x: 0.2, y: 0.2)), text: "2")
        let third = AnalysisAnnotation(kind: .label, geometry: .anchor(.init(x: 0.3, y: 0.3)), text: "3")
        model.setAnnotation(first)
        await gate.waitUntilEntered()
        model.setAnnotation(second)
        model.setAnnotation(third)
        await gate.open()
        await model.flushPendingSaves()

        #expect(model.saveError == nil)
        // The blocked first save and the newest one write; the superseded middle one is skipped.
        #expect(await gate.passCount == 2)
        let repository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: supportURL,
            sourceFolderIsWritable: false
        )
        guard case .exact(let persisted) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("Expected the chained case on disk")
            return
        }
        #expect(persisted.annotations.map(\.id) == [first.id, second.id, third.id])
    }

    @Test("A new case resolves loading even when an edit is saved right after it")
    func createCaseIsNotCancelledByLaterSave() async throws {
        let fixture = try AnalysisFixture(contents: "create case then edit")
        defer { fixture.remove() }
        let model = AnalysisWorkspaceModel(analyzers: [])
        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()
        let firstCaseID = try #require(model.analysisCase?.id)

        model.createCaseForCurrentRevision()
        #expect(model.loadState == .loading)
        model.selectWorkspaceMode(.osint)
        await model.flushPendingSaves()

        #expect(model.loadState == .ready)
        #expect(model.analysisCase?.id != firstCaseID)
        #expect(model.analysisCase?.workspaceMode == .osint)
    }

    @Test("A paste that finishes after another photo opened leaves the new workspace untouched")
    func pasteAfterSwitchKeepsNewWorkspace() async throws {
        let fixture = try AnalysisFixture(contents: "paste generation first")
        defer { fixture.remove() }
        let supportURL = fixture.directoryURL.appendingPathComponent("support", isDirectory: true)
        let secondURL = fixture.directoryURL.appendingPathComponent("second.jpg")
        try Data("paste generation second".utf8).write(to: secondURL)
        let gate = AnalysisArmableSaveGate()
        defer { Task { await gate.open() } }
        let model = AnalysisWorkspaceModel(analyzers: [], repositoryFactory: { folderURL in
            try await AnalysisCaseRepository.open(
                sourceFolderURL: folderURL,
                applicationSupportURL: supportURL,
                sourceFolderIsWritable: false,
                didLoadFallbackIndexForWriting: { await gate.passIfArmed() }
            )
        })
        let firstImage = ImageFile(url: fixture.fileURL)
        model.open(firstImage)
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()
        let firstRevision = try #require(model.currentRevision)

        await gate.arm()
        let pasted = AnalysisAnnotation(
            kind: .label, geometry: .anchor(.init(x: 0.5, y: 0.5)), text: "Pasted"
        )
        let paste = Task { try await model.pastePhotoAnnotations([pasted], to: firstImage) }
        await gate.waitUntilEntered()
        model.open(ImageFile(url: secondURL))
        await gate.open()
        try await paste.value
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()

        #expect(model.sourceURL == secondURL)
        #expect(model.analysisCase?.source.canonicalURL.lastPathComponent == "second.jpg")
        #expect(model.annotations.isEmpty)
        #expect(!model.canUndoPhotoAnnotation)
        let repository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: supportURL,
            sourceFolderIsWritable: false
        )
        guard case .exact(let firstCase) = await repository.loadMostRelevantCase(for: firstRevision) else {
            Issue.record("The paste must still be durable for its target photo")
            return
        }
        #expect(firstCase.annotations.count == 1)
    }

    @Test("Place lookups that finish after another case opened are dropped")
    func lookupResultsRequireTheRequestingCase() async throws {
        let fixture = try AnalysisFixture(contents: "lookup first")
        defer { fixture.remove() }
        let secondURL = fixture.directoryURL.appendingPathComponent("second.jpg")
        try Data("lookup second".utf8).write(to: secondURL)
        let model = AnalysisWorkspaceModel(analyzers: [])
        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }
        let firstCaseID = try #require(model.analysisCase?.id)
        model.open(ImageFile(url: secondURL))
        try await waitForAnalysisState { model.loadState == .ready }
        let secondCaseID = try #require(model.analysisCase?.id)

        let searched = AnalysisLocationEvidence(
            coordinate: AnalysisGeoCoordinate(latitude: 59.91, longitude: 10.75),
            source: .placeSearch,
            sourceDetail: "Oslo",
            placeName: "Oslo",
            placeNameSource: .placeSearch
        )
        #expect(!model.setInvestigationLocation(searched, requestedForCaseID: firstCaseID))
        #expect(!model.setInvestigationLocation(searched, requestedForCaseID: nil))
        #expect(model.mapState.investigationLocation == nil)
        #expect(model.setInvestigationLocation(searched, requestedForCaseID: secondCaseID))
        #expect(model.mapState.investigationLocation?.coordinate == searched.coordinate)

        #expect(!model.applyReverseGeocodedPlaceName(
            "Stale", at: searched.coordinate, requestedForCaseID: firstCaseID
        ))
        #expect(!model.applyReverseGeocodedPlaceName(
            "Moved",
            at: AnalysisGeoCoordinate(latitude: 1, longitude: 1),
            requestedForCaseID: secondCaseID
        ))
        #expect(model.mapState.investigationLocation?.placeName == "Oslo")
        #expect(model.applyReverseGeocodedPlaceName(
            "Oslo, Norway", at: searched.coordinate, requestedForCaseID: secondCaseID
        ))
        #expect(model.mapState.investigationLocation?.placeName == "Oslo, Norway")
        #expect(model.mapState.investigationLocation?.placeNameSource == .reverseGeocoded)
        await model.flushPendingSaves()
    }

    @Test("Leaving Analysis from outside after a failed save waits for the prompt")
    func externalCloseWaitsForUnsavedPrompt() async throws {
        let fixture = try AnalysisFixture(contents: "external close workspace")
        defer { fixture.remove() }
        let model = AnalysisWorkspaceModel(analyzers: [])
        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()

        var transitions = 0
        model.requestClose { transitions += 1 }
        #expect(transitions == 1)

        let casesDirectory = fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
        try blockAnalysisCasesDirectory(casesDirectory)
        model.setAnnotation(AnalysisAnnotation(
            kind: .label, geometry: .anchor(.init(x: 0.5, y: 0.5)), text: "Unsaved"
        ))
        await model.flushPendingSaves()
        #expect(model.saveError != nil)

        // Cancel drops the queued transition; the workspace's own Close then closes normally.
        model.requestClose { transitions += 1 }
        #expect(transitions == 1)
        guard case .close = model.pendingUnsavedChangesExit else {
            Issue.record("An external close after a failed save must ask first")
            return
        }
        model.cancelUnsavedChangesExit()
        #expect(model.requestClose() == false)
        #expect(await model.completeUnsavedChangesExit(.close, retryingSave: false))
        #expect(transitions == 1)

        // Discard runs the external transition itself instead of the workspace's Close, even
        // though SwiftUI's alert binding dismisses the prompt before the async button work runs.
        model.setAnnotation(AnalysisAnnotation(
            kind: .label, geometry: .anchor(.init(x: 0.6, y: 0.6)), text: "Unsaved again"
        ))
        await model.flushPendingSaves()
        model.requestClose { transitions += 1 }
        let exit = try #require(model.pendingUnsavedChangesExit)
        model.dismissUnsavedChangesPrompt()
        #expect(await model.completeUnsavedChangesExit(exit, retryingSave: false) == false)
        #expect(transitions == 2)
    }

    @Test("A rapid reopen still waits for an in-flight folder-map save")
    func reopenWaitsForFolderMapSave() async throws {
        let fixture = try AnalysisFixture(contents: "folder map chain")
        defer { fixture.remove() }
        let supportURL = fixture.directoryURL.appendingPathComponent("support", isDirectory: true)
        let gate = AnalysisArmableSaveGate()
        defer { Task { await gate.open() } }
        let model = AnalysisWorkspaceModel(analyzers: [], repositoryFactory: { folderURL in
            try await AnalysisCaseRepository.open(
                sourceFolderURL: folderURL,
                applicationSupportURL: supportURL,
                sourceFolderIsWritable: false,
                didLoadFallbackIndexForWriting: { await gate.passIfArmed() }
            )
        })
        let image = ImageFile(url: fixture.fileURL)
        model.open(image)
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()

        await gate.arm()
        let marker = AnalysisMapAnnotation(
            kind: .marker,
            geometry: .point(AnalysisGeoCoordinate(latitude: 59.91, longitude: 10.75)),
            text: "Folder marker"
        )
        model.setGlobalMapAnnotation(marker)
        await gate.waitUntilEntered()
        model.open(image)
        model.open(image)
        try await Task.sleep(for: .milliseconds(100))
        // The reload must not read the folder map before the blocked save lands.
        #expect(model.loadState == .loading)
        await gate.open()
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()
        #expect(model.globalMapAnnotations.map(\.id) == [marker.id])
    }

    @Test("Termination saving does not wait for a stalled photo load")
    func terminationSaveSkipsStalledLoad() async throws {
        let fixture = try AnalysisFixture(contents: "stalled load")
        defer { fixture.remove() }
        let gate = AnalysisRepositoryConstructionGate()
        defer { Task { await gate.open() } }
        let model = AnalysisWorkspaceModel(analyzers: [], repositoryFactory: { folderURL in
            await gate.wait()
            return try await AnalysisCaseRepository.open(sourceFolderURL: folderURL)
        })
        model.open(ImageFile(url: fixture.fileURL))
        await gate.waitUntilEntered()
        #expect(model.loadState == .loading)

        #expect(await model.savePendingChanges(waitingForLoad: false))
        #expect(model.loadState == .loading)
        await gate.open()
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()
    }

    @Test("Paste into the open photo keeps edits made while earlier saves are pending")
    func pasteKeepsConcurrentEdits() async throws {
        let fixture = try AnalysisFixture(contents: "paste concurrent edits")
        defer { fixture.remove() }
        let supportURL = fixture.directoryURL.appendingPathComponent("support", isDirectory: true)
        let gate = AnalysisArmableSaveGate()
        defer { Task { await gate.open() } }
        let model = AnalysisWorkspaceModel(analyzers: [], repositoryFactory: { folderURL in
            try await AnalysisCaseRepository.open(
                sourceFolderURL: folderURL,
                applicationSupportURL: supportURL,
                sourceFolderIsWritable: false,
                didLoadFallbackIndexForWriting: { await gate.passIfArmed() }
            )
        })
        let image = ImageFile(url: fixture.fileURL)
        model.open(image)
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()
        let revision = try #require(model.currentRevision)

        await gate.arm()
        let first = AnalysisAnnotation(kind: .label, geometry: .anchor(.init(x: 0.1, y: 0.1)), text: "Before")
        model.setAnnotation(first)
        await gate.waitUntilEntered()
        let source = AnalysisAnnotation(kind: .label, geometry: .anchor(.init(x: 0.5, y: 0.5)), text: "Pasted")
        let paste = Task { try await model.pastePhotoAnnotations([source], to: image) }
        // The paste lands in the live case while the earlier save is still blocked.
        try await waitForAnalysisState { model.annotations.count == 2 }
        let during = AnalysisAnnotation(kind: .label, geometry: .anchor(.init(x: 0.9, y: 0.9)), text: "During")
        model.setAnnotation(during)
        await gate.open()
        try await paste.value
        await model.flushPendingSaves()

        #expect(model.annotations.count == 3)
        #expect(model.canUndoPhotoAnnotation)
        let repository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: supportURL,
            sourceFolderIsWritable: false
        )
        guard case .exact(let persisted) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("Expected the pasted case on disk")
            return
        }
        #expect(persisted.annotations.map(\.id) == model.annotations.map(\.id))
        #expect(persisted.annotations.first?.id == first.id)
        #expect(persisted.annotations.last?.id == during.id)
    }

    @Test("A previous photo's save that fails after switching is reported and retried")
    func backgroundSaveFailureIsReported() async throws {
        let fixture = try AnalysisFixture(contents: "background failure first")
        defer { fixture.remove() }
        let supportURL = fixture.directoryURL.appendingPathComponent("support", isDirectory: true)
        let secondURL = fixture.directoryURL.appendingPathComponent("second.jpg")
        try Data("background failure second".utf8).write(to: secondURL)
        let failures = AnalysisSaveFailureInjector()
        let model = AnalysisWorkspaceModel(analyzers: [], repositoryFactory: { folderURL in
            try await AnalysisCaseRepository.open(
                sourceFolderURL: folderURL,
                applicationSupportURL: supportURL,
                sourceFolderIsWritable: false,
                didLoadFallbackIndexForWriting: { try await failures.consume() }
            )
        })
        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()
        let revision = try #require(model.currentRevision)

        await failures.failNext()
        let annotation = AnalysisAnnotation(
            kind: .label, geometry: .anchor(.init(x: 0.3, y: 0.7)), text: "Left behind"
        )
        model.setAnnotation(annotation)
        model.open(ImageFile(url: secondURL))
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()

        let message = try #require(model.saveError)
        #expect(message.contains("source.jpg"))
        #expect(model.requestClose() == false)
        model.cancelUnsavedChangesExit()

        // Try Again reloads the open photo but keeps the earlier photo's failed save.
        model.retry()
        try await waitForAnalysisState { model.loadState == .ready }
        #expect(model.saveError?.contains("source.jpg") == true)

        // A rename of that folder is refused while the failed save is outstanding.
        await #expect(throws: AnalysisRenameQuiescenceError.self) {
            try await model.beginRenameQuiescence(in: fixture.directoryURL)
        }

        model.retryFailedSave()
        await model.flushPendingSaves()
        #expect(model.saveError == nil)
        let repository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: supportURL,
            sourceFolderIsWritable: false
        )
        guard case .exact(let persisted) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("Retry Save must persist the previous photo's case")
            return
        }
        #expect(persisted.annotations.map(\.id) == [annotation.id])
    }

    @Test("Pasting into a photo whose earlier save failed pastes into its unsaved copy")
    func pasteIntoBackgroundFailedPhoto() async throws {
        let fixture = try AnalysisFixture(contents: "background paste first")
        defer { fixture.remove() }
        let supportURL = fixture.directoryURL.appendingPathComponent("support", isDirectory: true)
        let secondURL = fixture.directoryURL.appendingPathComponent("second.jpg")
        try Data("background paste second".utf8).write(to: secondURL)
        let failures = AnalysisSaveFailureInjector()
        let model = AnalysisWorkspaceModel(analyzers: [], repositoryFactory: { folderURL in
            try await AnalysisCaseRepository.open(
                sourceFolderURL: folderURL,
                applicationSupportURL: supportURL,
                sourceFolderIsWritable: false,
                didLoadFallbackIndexForWriting: { try await failures.consume() }
            )
        })
        let firstImage = ImageFile(url: fixture.fileURL)
        model.open(firstImage)
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()
        let revision = try #require(model.currentRevision)

        await failures.failNext()
        let leftBehind = AnalysisAnnotation(
            kind: .label, geometry: .anchor(.init(x: 0.3, y: 0.7)), text: "Left behind"
        )
        model.setAnnotation(leftBehind)
        model.open(ImageFile(url: secondURL))
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()
        #expect(model.saveError?.contains("source.jpg") == true)

        let pasted = AnalysisAnnotation(
            kind: .label, geometry: .anchor(.init(x: 0.6, y: 0.2)), text: "Pasted"
        )
        try await model.pastePhotoAnnotations([pasted], to: firstImage)
        await model.flushPendingSaves()

        #expect(model.saveError == nil)
        let repository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: supportURL,
            sourceFolderIsWritable: false
        )
        guard case .exact(let persisted) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("The paste must land on the previous photo's case")
            return
        }
        #expect(persisted.annotations.count == 2)
        #expect(persisted.annotations.first?.id == leftBehind.id)
    }

    @Test("Reopening a photo whose save failed while it was left adopts the unsaved edits")
    func reopenAdoptsFailedBackgroundSave() async throws {
        let fixture = try AnalysisFixture(contents: "reopen adoption first")
        defer { fixture.remove() }
        let supportURL = fixture.directoryURL.appendingPathComponent("support", isDirectory: true)
        let secondURL = fixture.directoryURL.appendingPathComponent("second.jpg")
        try Data("reopen adoption second".utf8).write(to: secondURL)
        let gate = AnalysisArmableSaveGate()
        defer { Task { await gate.open() } }
        let failures = AnalysisSaveFailureInjector()
        let model = AnalysisWorkspaceModel(analyzers: [], repositoryFactory: { folderURL in
            try await AnalysisCaseRepository.open(
                sourceFolderURL: folderURL,
                applicationSupportURL: supportURL,
                sourceFolderIsWritable: false,
                didLoadFallbackIndexForWriting: {
                    await gate.passIfArmed()
                    try await failures.consume()
                }
            )
        })
        let firstImage = ImageFile(url: fixture.fileURL)
        model.open(firstImage)
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()
        let revision = try #require(model.currentRevision)

        await gate.arm()
        await failures.failNext()
        let annotation = AnalysisAnnotation(
            kind: .label, geometry: .anchor(.init(x: 0.4, y: 0.4)), text: "Slow then failed"
        )
        model.setAnnotation(annotation)
        await gate.waitUntilEntered()
        model.open(ImageFile(url: secondURL))
        model.open(firstImage)
        await gate.open()
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()

        // The reload shows the unsaved edits as this case's failed save, not the older disk copy.
        #expect(model.annotations.map(\.id) == [annotation.id])
        #expect(model.saveError != nil)

        model.retryFailedSave()
        await model.flushPendingSaves()
        #expect(model.saveError == nil)
        let repository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: supportURL,
            sourceFolderIsWritable: false
        )
        guard case .exact(let persisted) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("Retry Save must persist the adopted edits")
            return
        }
        #expect(persisted.annotations.map(\.id) == [annotation.id])
    }

    @Test("Termination saves every window before reporting a failing one")
    func terminationFlushSavesAllWindows() async throws {
        let failing = try AnalysisFixture(contents: "termination failing window")
        defer { failing.remove() }
        let healthy = try AnalysisFixture(contents: "termination healthy window")
        defer { healthy.remove() }
        let failingModel = AnalysisWorkspaceModel(analyzers: [])
        let healthyModel = AnalysisWorkspaceModel(analyzers: [])
        failingModel.open(ImageFile(url: failing.fileURL))
        healthyModel.open(ImageFile(url: healthy.fileURL))
        try await waitForAnalysisState {
            failingModel.loadState == .ready && healthyModel.loadState == .ready
        }
        await failingModel.flushPendingSaves()
        await healthyModel.flushPendingSaves()
        let healthyRevision = try #require(healthyModel.currentRevision)

        let casesDirectory = failing.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
        try blockAnalysisCasesDirectory(casesDirectory)
        failingModel.setAnnotation(AnalysisAnnotation(
            kind: .label, geometry: .anchor(.init(x: 0.5, y: 0.5)), text: "Cannot save"
        ))
        let healthyEdit = AnalysisAnnotation(
            kind: .label, geometry: .anchor(.init(x: 0.2, y: 0.2)), text: "Saved on quit"
        )
        healthyModel.setAnnotation(healthyEdit)

        let flush = AnalysisWorkspaceTerminationFlush()
        flush.register(failingModel)
        flush.register(healthyModel)
        await #expect(throws: AnalysisTerminationSaveError.self) { try await flush.flush() }

        #expect(failingModel.saveError != nil)
        #expect(healthyModel.saveError == nil)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: healthy.directoryURL)
        guard case .exact(let persisted) = await repository.loadMostRelevantCase(for: healthyRevision) else {
            Issue.record("The healthy window's edit must be saved")
            return
        }
        #expect(persisted.annotations.map(\.id) == [healthyEdit.id])
    }

    @Test("A slow Retry Save does not perform an exit that was replaced meanwhile")
    func supersededExitDoesNotRunAfterSlowRetry() async throws {
        let fixture = try AnalysisFixture(contents: "superseded exit first")
        defer { fixture.remove() }
        let supportURL = fixture.directoryURL.appendingPathComponent("support", isDirectory: true)
        let secondURL = fixture.directoryURL.appendingPathComponent("second.jpg")
        try Data("superseded exit second".utf8).write(to: secondURL)
        let gate = AnalysisArmableSaveGate()
        defer { Task { await gate.open() } }
        let failures = AnalysisSaveFailureInjector()
        let model = AnalysisWorkspaceModel(analyzers: [], repositoryFactory: { folderURL in
            try await AnalysisCaseRepository.open(
                sourceFolderURL: folderURL,
                applicationSupportURL: supportURL,
                sourceFolderIsWritable: false,
                didLoadFallbackIndexForWriting: {
                    try await failures.consume()
                    await gate.passIfArmed()
                }
            )
        })
        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()

        await failures.failNext()
        model.setAnnotation(AnalysisAnnotation(
            kind: .label, geometry: .anchor(.init(x: 0.5, y: 0.5)), text: "Unsaved"
        ))
        await model.flushPendingSaves()
        #expect(model.saveError != nil)

        var transitions: [Int] = []
        model.requestClose { transitions.append(1) }
        let exit = try #require(model.pendingUnsavedChangesExit)
        model.dismissUnsavedChangesPrompt()
        await gate.arm()
        let completion = Task { await model.completeUnsavedChangesExit(exit, retryingSave: true) }
        await gate.waitUntilEntered()
        // While the retry is still writing, the user leaves another way.
        model.requestClose { transitions.append(2) }
        #expect(transitions == [2])
        await gate.open()

        #expect(await completion.value == false)
        #expect(transitions == [2])
        #expect(model.saveError == nil)
    }

    @Test("Browser commands that would change the hidden selection's files are ignored in Analysis")
    func analysisSuppressesHiddenSelectionCommands() {
        let suppressed: [AppCommand] = [
            .deleteSelected, .moveRejectedToFolder, .rotateClockwise, .rotateCounterclockwise,
            .renameSelected, .setRating(.five), .setLabel(.red), .removeAllIPTC, .pasteIPTCMetadata,
        ]
        for command in suppressed {
            #expect(MainViewMode.imageAnalysis.suppressesHiddenSelectionCommand(command))
            #expect(!MainViewMode.browser.suppressesHiddenSelectionCommand(command))
        }
        #expect(!MainViewMode.imageAnalysis.suppressesHiddenSelectionCommand(.selectNextImage))
        #expect(!MainViewMode.imageAnalysis.suppressesHiddenSelectionCommand(.openFolder))
    }

    @Test("Pixel readout samples full resolution only when it matches the displayed source")
    func inspectionColorSourceSelection() throws {
        let context = try #require(CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let fullResolution = try #require(context.makeImage())
        let preview = try #require(context.makeImage())

        let matched = ImageInspectionColorSource.select(
            fullResolution: fullResolution, fullResolutionMatchesSource: true, preview: preview
        )
        #expect(matched?.source == .fullResolution)
        #expect(matched?.image === fullResolution)

        let stale = ImageInspectionColorSource.select(
            fullResolution: fullResolution, fullResolutionMatchesSource: false, preview: preview
        )
        #expect(stale?.source == .preview)
        #expect(stale?.image === preview)

        let loading = ImageInspectionColorSource.select(
            fullResolution: nil, fullResolutionMatchesSource: true, preview: preview
        )
        #expect(loading?.source == .preview)
        #expect(ImageInspectionColorSource.select(
            fullResolution: nil, fullResolutionMatchesSource: false, preview: nil
        ) == nil)
    }

    @Test("Version nine annotations decode without counter metadata")
    func migratesVersionNineCounterMetadata() async throws {
        let fixture = try AnalysisFixture(contents: "legacy annotations")
        defer { fixture.remove() }
        var analysisCase = AnalysisCase.create(for: try await SourceImageRevision.capture(at: fixture.fileURL))
        analysisCase.setAnnotation(AnalysisAnnotation(kind: .label, geometry: .anchor(.init(x: 0.2, y: 0.2)), text: "Existing"))
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(analysisCase)) as? [String: Any])
        object["schemaVersion"] = 9
        let migrated = try AnalysisCase.decodeVersion(from: JSONSerialization.data(withJSONObject: object), schemaVersion: 9, using: JSONDecoder())
        #expect(migrated.schemaVersion == AnalysisCase.currentSchemaVersion)
        #expect(migrated.annotations.first?.counterNumber == nil)
        #expect(migrated.annotations.first?.text == "Existing")
        try migrated.validateForPersistence()
    }

    @Test("Persisted counters reject duplicate and noncontiguous numbers", arguments: [1, 3])
    func rejectsMalformedPersistedCounterSequence(secondNumber: Int) async throws {
        let fixture = try AnalysisFixture(contents: "malformed counter source")
        defer { fixture.remove() }
        var analysisCase = AnalysisCase.create(for: try await SourceImageRevision.capture(at: fixture.fileURL))
        analysisCase.setAnnotation(AnalysisAnnotation(kind: .counter, geometry: .anchor(.init(x: 0.2, y: 0.2))))
        analysisCase.setAnnotation(AnalysisAnnotation(kind: .counter, geometry: .anchor(.init(x: 0.4, y: 0.2))))
        analysisCase.annotations[1].counterNumber = secondNumber
        let decoded = try JSONDecoder().decode(AnalysisCase.self, from: JSONEncoder().encode(analysisCase))
        #expect(throws: AnalysisCaseValidationError.invalidAnnotations) { try decoded.validateForPersistence() }
    }

    @Test("Counter numbers require positive values and anchor geometry")
    func counterValidation() throws {
        var counter = AnalysisAnnotation(kind: .counter, geometry: .anchor(.init(x: 0.2, y: 0.2)), counterNumber: 1)
        try counter.validate()
        counter.counterNumber = 0
        #expect(throws: AnalysisAnnotationValidationError.invalidCounterNumber) { try counter.validate() }
        counter.counterNumber = 1
        counter.geometry = .segment(start: .init(x: 0, y: 0), end: .init(x: 1, y: 1))
        #expect(throws: AnalysisAnnotationValidationError.invalidGeometry) { try counter.validate() }
    }

    @Test("Sidebar navigation preserves the active tab through loading and saved case preferences",
          arguments: [AnalysisWorkspaceMode.pixelAnalysis, .osint])
    func sidebarNavigationPreservesWorkspaceMode(mode: AnalysisWorkspaceMode) async throws {
        let fixture = try AnalysisFixture(contents: "first analysis image")
        defer { fixture.remove() }
        let secondURL = fixture.directoryURL.appendingPathComponent("second.jpg")
        let thirdURL = fixture.directoryURL.appendingPathComponent("third.jpg")
        try Data("second analysis image".utf8).write(to: secondURL)
        try Data("third analysis image".utf8).write(to: thirdURL)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        let revision = try await SourceImageRevision.capture(at: thirdURL)
        var savedCase = AnalysisCase.create(for: revision)
        savedCase.setWorkspaceMode(mode == .pixelAnalysis ? .osint : .pixelAnalysis)
        try await repository.save(savedCase)
        let model = AnalysisWorkspaceModel(analyzers: [])
        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }
        model.selectWorkspaceMode(mode)
        await model.flushPendingSaves()

        model.openImageInCurrentWorkspace(ImageFile(url: secondURL))
        #expect(model.loadState == .loading)
        #expect(model.workspaceMode == mode)
        model.openImageInCurrentWorkspace(ImageFile(url: thirdURL))
        #expect(model.workspaceMode == mode)
        try await waitForAnalysisState { model.loadState == .ready }
        #expect(model.sourceURL == thirdURL)
        #expect(model.workspaceMode == mode)
        #expect(model.analysisCase?.workspaceMode == mode)
        await model.flushPendingSaves()

        // Opening Analysis afresh still restores the destination's saved preference.
        model.open(ImageFile(url: thirdURL))
        try await waitForAnalysisState { model.loadState == .ready }
        #expect(model.workspaceMode == mode)
    }

    @Test("linked map markers share photo annotation names with numbered suffixes")
    func linkedMapMarkerNames() {
        let firstPhotoAnnotation = AnalysisAnnotation(
            kind: .label,
            geometry: .anchor(AnalysisNormalizedPoint(x: 0.2, y: 0.3)),
            text: "  Doorway  "
        )
        let secondPhotoAnnotation = AnalysisAnnotation(
            kind: .rectangle,
            geometry: .bounds(AnalysisNormalizedBounds(
                minimum: AnalysisNormalizedPoint(x: 0.1, y: 0.1),
                maximum: AnalysisNormalizedPoint(x: 0.4, y: 0.4)
            ))
        )
        let coordinate = AnalysisGeoCoordinate(latitude: 59.91, longitude: 10.75)
        var markers = [
            AnalysisMapAnnotation(
                kind: .marker,
                geometry: .point(coordinate),
                text: "Old name",
                linkedPhotoLabelID: firstPhotoAnnotation.id
            ),
            AnalysisMapAnnotation(
                kind: .marker,
                geometry: .point(coordinate),
                linkedPhotoLabelID: firstPhotoAnnotation.id
            ),
            AnalysisMapAnnotation(
                kind: .line,
                geometry: .segment(
                    start: coordinate,
                    end: AnalysisGeoCoordinate(latitude: 59.92, longitude: 10.76)
                ),
                text: "Linked line name stays independent",
                linkedPhotoLabelID: firstPhotoAnnotation.id
            ),
            AnalysisMapAnnotation(
                kind: .marker,
                geometry: .point(coordinate),
                linkedPhotoLabelID: secondPhotoAnnotation.id
            ),
            AnalysisMapAnnotation(
                kind: .marker,
                geometry: .point(coordinate),
                linkedPhotoLabelID: firstPhotoAnnotation.id
            )
        ]

        let changed = AnalysisLinkedMapMarkerNaming.normalize(
            &markers,
            using: [firstPhotoAnnotation, secondPhotoAnnotation],
            now: Date(timeIntervalSince1970: 100)
        )

        #expect(changed)
        #expect(markers.map(\.text) == [
            "Doorway",
            "Doorway 2",
            "Linked line name stays independent",
            "Rectangle 2",
            "Doorway 3"
        ])

        markers.removeFirst()
        AnalysisLinkedMapMarkerNaming.normalize(
            &markers,
            using: [firstPhotoAnnotation, secondPhotoAnnotation],
            now: Date(timeIntervalSince1970: 200)
        )
        #expect(markers[0].text == "Doorway")
        #expect(markers[3].text == "Doorway 2")
    }

    @Test("map annotation copies receive new identities and preserve destination-compatible links")
    func copiesMapAnnotationsBetweenPhotoAndGlobalOwners() throws {
        let caseID = UUID()
        let photoAnnotationID = UUID()
        let source = AnalysisMapAnnotation(
            kind: .marker,
            geometry: .point(AnalysisGeoCoordinate(latitude: 59.91, longitude: 10.75)),
            text: "Subject location",
            style: AnalysisMapAnnotationStyle(
                color: .palette(.cyan),
                lineWidthPoints: 3,
                fillOpacity: 0.25
            ),
            isVisible: false,
            linkedPhotoLabelID: photoAnnotationID,
            now: Date(timeIntervalSince1970: 10)
        )

        let globalCopy = source.copiedToGlobal(
            caseID: caseID,
            now: Date(timeIntervalSince1970: 20)
        )
        #expect(globalCopy.id != source.id)
        #expect(globalCopy.annotation.geometry == source.geometry)
        #expect(globalCopy.annotation.text == source.text)
        #expect(globalCopy.annotation.style == source.style)
        #expect(globalCopy.annotation.isVisible == source.isVisible)
        #expect(globalCopy.annotation.linkedPhotoLabelID == nil)
        #expect(globalCopy.photoAnnotationReferences == [
            AnalysisPhotoAnnotationReference(
                caseID: caseID,
                annotationID: photoAnnotationID
            )
        ])

        let photoCopy = globalCopy.copiedToPhoto(
            caseID: caseID,
            now: Date(timeIntervalSince1970: 30)
        )
        #expect(photoCopy.id != globalCopy.id)
        #expect(photoCopy.geometry == source.geometry)
        #expect(photoCopy.text == source.text)
        #expect(photoCopy.style == source.style)
        #expect(photoCopy.isVisible == source.isVisible)
        #expect(photoCopy.linkedPhotoLabelID == photoAnnotationID)
        #expect(photoCopy.createdAt == Date(timeIntervalSince1970: 30))
        try photoCopy.validate()
    }

    @Test("new cases are source-bound and default to original Pixel Analysis")
    func createsSourceBoundCase() async throws {
        let fixture = try AnalysisFixture(contents: "original")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)

        let analysisCase = AnalysisCase.create(
            for: revision,
            appBuild: "test",
            now: Date(timeIntervalSince1970: 100)
        )

        #expect(analysisCase.schemaVersion == AnalysisCase.currentSchemaVersion)
        #expect(analysisCase.source == revision)
        #expect(analysisCase.workspaceMode == .pixelAnalysis)
        #expect(analysisCase.displayPreference == .original)
        #expect(analysisCase.annotations.isEmpty)
        #expect(analysisCase.timestampEvidence.isEmpty)
        #expect(analysisCase.observations.isEmpty)
        #expect(analysisCase.mapState == AnalysisMapState())
        #expect(analysisCase.createdByAppBuild == "test")
        try analysisCase.validateForPersistence()
    }

    @Test("repository reopens the exact source revision without changing source bytes")
    func persistsAndReopensExactRevision() async throws {
        let fixture = try AnalysisFixture(contents: "source bytes")
        defer { fixture.remove() }
        let before = try Data(contentsOf: fixture.fileURL)
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        let analysisCase = AnalysisCase.create(for: revision, appBuild: "test")

        try await repository.save(analysisCase)
        let match = await repository.loadMostRelevantCase(for: revision)

        guard case .exact(let reopened) = match else {
            Issue.record("Expected the exact persisted source revision")
            return
        }
        #expect(reopened.id == analysisCase.id)
        #expect(reopened.source.relationship(to: revision) == .exactRevision)
        #expect(try Data(contentsOf: fixture.fileURL) == before)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.fileURL.deletingPathExtension().appendingPathExtension("xmp").path
        ))
    }

    @Test("repository recovers an exact case from backup after an interrupted primary write")
    func recoversExactCaseFromBackup() async throws {
        let fixture = try AnalysisFixture(contents: "case recovery source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        var analysisCase = AnalysisCase.create(
            for: revision,
            appBuild: "test",
            now: Date(timeIntervalSince1970: 100)
        )
        analysisCase.title = "Recoverable case"
        try await repository.save(analysisCase)
        analysisCase.title = "Latest case"
        analysisCase.updatedAt = Date(timeIntervalSince1970: 200)
        try await repository.save(analysisCase)

        let caseURL = fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
            .appendingPathComponent(
                "\(analysisCase.id.uuidString.lowercased()).analysis.json"
            )
        let backupURL = caseURL.appendingPathExtension("backup")
        let backupBeforeRecovery = try Data(contentsOf: backupURL)
        let interruptedPrimary = Data(#"{"schemaVersion":9,"title":"partial""#.utf8)
        try interruptedPrimary.write(to: caseURL)

        let reopenedRepository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        let load = await reopenedRepository.loadMostRelevantCaseWithStorage(for: revision)

        guard case .exact(let recovered) = load.match else {
            Issue.record("Expected the exact case from the bounded backup")
            return
        }
        #expect(recovered.id == analysisCase.id)
        #expect(recovered.title == "Recoverable case")
        #expect(load.storage == .folderLocal)
        #expect(try Data(contentsOf: caseURL) == interruptedPrimary)
        #expect(try Data(contentsOf: backupURL) == backupBeforeRecovery)
    }

    @Test("read-only photo folders use indexed Application Support case storage")
    func readOnlyFolderCaseFallback() async throws {
        let fixture = try AnalysisFixture(contents: "read-only source")
        defer { fixture.remove() }
        let applicationSupportURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "apa-analysis-support-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: applicationSupportURL) }
        let sourceBefore = try Data(contentsOf: fixture.fileURL)
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let analysisCase = AnalysisCase.create(for: revision, appBuild: "test")
        let repository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: applicationSupportURL,
            sourceFolderIsWritable: false
        )

        let storage = try await repository.save(analysisCase)

        #expect(storage == .applicationSupport)
        #expect(storage.portabilityWarning?.contains("will not automatically travel") == true)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.directoryURL
                .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
                .appendingPathComponent(
                    "\(analysisCase.id.uuidString.lowercased()).analysis.json"
                ).path
        ))
        let fallbackRoot = applicationSupportURL
            .appendingPathComponent("AnalysisCases", isDirectory: true)
        #expect(FileManager.default.fileExists(
            atPath: fallbackRoot
                .appendingPathComponent("cases", isDirectory: true)
                .appendingPathComponent(
                    "\(analysisCase.id.uuidString.lowercased()).analysis.json"
                ).path
        ))
        let indexURL = fallbackRoot.appendingPathComponent("index.analysis.json")
        let indexObject = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: indexURL)) as? [String: Any]
        )
        let entries = try #require(indexObject["cases"] as? [[String: Any]])
        let indexedSource = try #require(entries.first?["source"] as? [String: Any])
        #expect(indexedSource["sha256"] as? String == revision.sha256)

        let reopenedRepository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: applicationSupportURL,
            sourceFolderIsWritable: false
        )
        let load = await reopenedRepository.loadMostRelevantCaseWithStorage(for: revision)
        guard case .exact(let reopened) = load.match else {
            Issue.record("Expected the fallback case to reopen after repository recreation")
            return
        }
        #expect(reopened.id == analysisCase.id)
        #expect(load.storage == .applicationSupport)
        #expect(try Data(contentsOf: fixture.fileURL) == sourceBefore)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.fileURL.deletingPathExtension().appendingPathExtension("xmp").path
        ))
    }

    @Test("read-only folder map storage reopens from Application Support")
    func readOnlyFolderMapFallback() async throws {
        let fixture = try AnalysisFixture(contents: "folder map source")
        defer { fixture.remove() }
        let applicationSupportURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "apa-analysis-map-support-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: applicationSupportURL) }
        let repository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: applicationSupportURL,
            sourceFolderIsWritable: false
        )
        var document = AnalysisFolderMapDocument.create(now: Date(timeIntervalSince1970: 1))
        document.setAnnotation(AnalysisGlobalMapAnnotation(annotation: AnalysisMapAnnotation(
            kind: .marker,
            geometry: .point(AnalysisGeoCoordinate(latitude: 59.91, longitude: 10.75)),
            text: "Shared landmark",
            now: Date(timeIntervalSince1970: 2)
        )), now: Date(timeIntervalSince1970: 2))

        let storage = try await repository.saveFolderMapDocument(document)
        let reopenedRepository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: applicationSupportURL,
            sourceFolderIsWritable: false
        )
        let load = await reopenedRepository.loadFolderMapDocumentWithStorage()

        #expect(storage == .applicationSupport)
        #expect(load.storage == .applicationSupport)
        #expect(load.document == document)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.directoryURL
                .appendingPathComponent(".photo_analysis/folder-map.analysis.json").path
        ))
    }

    @Test("folder-local analysis wins an equal fallback revision when writing resumes")
    func folderLocalPreferredAfterFallback() async throws {
        let fixture = try AnalysisFixture(contents: "portable source")
        defer { fixture.remove() }
        let applicationSupportURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "apa-analysis-preference-support-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: applicationSupportURL) }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let analysisCase = AnalysisCase.create(for: revision, appBuild: "test")

        let fallbackRepository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: applicationSupportURL,
            sourceFolderIsWritable: false
        )
        #expect(try await fallbackRepository.save(analysisCase) == .applicationSupport)

        let writableRepository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: applicationSupportURL,
            sourceFolderIsWritable: true
        )
        #expect(try await writableRepository.save(analysisCase) == .folderLocal)
        let load = await writableRepository.loadMostRelevantCaseWithStorage(for: revision)
        #expect(load.storage == .folderLocal)
    }

    @Test("newer fallback index blocks an older writer")
    func newerFallbackIndexBlocksSave() async throws {
        let fixture = try AnalysisFixture(contents: "future index source")
        defer { fixture.remove() }
        let applicationSupportURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "apa-analysis-future-support-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: applicationSupportURL) }
        let indexURL = applicationSupportURL
            .appendingPathComponent("AnalysisCases", isDirectory: true)
            .appendingPathComponent("index.analysis.json")
        try FileManager.default.createDirectory(
            at: indexURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(#"{"schemaVersion":2,"cases":[],"folderMaps":[]}"#.utf8)
            .write(to: indexURL)
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let repository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: applicationSupportURL,
            sourceFolderIsWritable: false
        )

        await #expect(throws: AtomicJSONDocumentStoreError.newerSchemaRequiresReadOnly(
            found: 2,
            supported: 1
        )) {
            try await repository.save(AnalysisCase.create(for: revision, appBuild: "test"))
        }
    }

    @Test("workspace stays usable and exposes fallback portability state")
    func workspaceUsesFallbackStorage() async throws {
        let fixture = try AnalysisFixture(contents: "workspace fallback source")
        defer { fixture.remove() }
        let applicationSupportURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "apa-analysis-workspace-support-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: applicationSupportURL) }
        let counter = AnalysisInvocationCounter()
        let model = AnalysisWorkspaceModel(
            analyzers: [ImmediateAnalysisAnalyzer(counter: counter)],
            repositoryFactory: { folderURL in
                try await AnalysisCaseRepository.open(
                    sourceFolderURL: folderURL,
                    applicationSupportURL: applicationSupportURL,
                    sourceFolderIsWritable: false
                )
            }
        )

        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }

        #expect(model.analysisCase != nil)
        #expect(model.caseStorage == .applicationSupport)
        #expect(model.storagePortabilityWarning?.contains("Application Support") == true)
        // Ready is published as the fast analyzers are started; each runs in its own task.
        try await waitForAnalysisState { counter.count == 1 }
        #expect(counter.count == 1)
    }

    @Test("Navigating a folder decodes each case file once instead of once per photo")
    func navigationDecodesCasesLinearly() async throws {
        let fixture = try AnalysisFixture(contents: "linear navigation 0")
        defer { fixture.remove() }
        var imageURLs = [fixture.fileURL]
        for index in 1..<6 {
            let url = fixture.directoryURL.appendingPathComponent("photo-\(index).jpg")
            try Data("linear navigation \(index)".utf8).write(to: url)
            imageURLs.append(url)
        }
        let setup = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        for url in imageURLs {
            try await setup.save(AnalysisCase.create(for: try await SourceImageRevision.capture(at: url)))
        }
        // Settle the stamps the way files written in an earlier session would be.
        let casesDirectory = fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
        let past = Date(timeIntervalSinceNow: -3_600)
        for file in try FileManager.default.contentsOfDirectory(atPath: casesDirectory.path) {
            try FileManager.default.setAttributes(
                [.modificationDate: past],
                ofItemAtPath: casesDirectory.appendingPathComponent(file).path
            )
        }
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: casesDirectory.path)

        let opened = AnalysisOpenedRepositories()
        let model = AnalysisWorkspaceModel(analyzers: [], repositoryFactory: { folderURL in
            let repository = try await AnalysisCaseRepository.open(sourceFolderURL: folderURL)
            opened.repositories.append(repository)
            return repository
        })
        for url in imageURLs + imageURLs.reversed() {
            model.open(ImageFile(url: url))
            try await waitForAnalysisState { model.loadState == .ready }
            #expect(model.analysisCase?.source.canonicalURL.lastPathComponent == url.lastPathComponent)
            #expect(model.folderAnalysisCases.count == imageURLs.count)
        }

        #expect(opened.repositories.count == 1)
        let repository = try #require(opened.repositories.first)
        // The old load path decoded every case twice per photo: 2 × 6 × 12 = 144 decodes.
        #expect(await repository.caseDecodeCount == imageURLs.count)
    }

    @Test("A viewed photo gets no case file until it is edited; badges and folder map stay correct")
    func viewedPhotoCreatesNoCaseUntilEdited() async throws {
        let fixture = try AnalysisFixture(contents: "lazy case first")
        defer { fixture.remove() }
        let secondURL = fixture.directoryURL.appendingPathComponent("second.jpg")
        try Data("lazy case second".utf8).write(to: secondURL)
        let first = ImageFile(url: fixture.fileURL)
        let second = ImageFile(url: secondURL)
        let casesDirectory = fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
        func caseFiles() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: casesDirectory.path)) ?? [])
                .filter { $0.hasSuffix(".analysis.json") }
        }
        let counter = AnalysisInvocationCounter()
        let model = AnalysisWorkspaceModel(analyzers: [ImmediateAnalysisAnalyzer(counter: counter)])

        model.open(first)
        try await waitForAnalysisState { model.loadState == .ready }
        try await waitForAnalysisState {
            model.analysisRunner.runs.first?.status == .completed
        }
        model.open(second)
        try await waitForAnalysisState { model.loadState == .ready }
        await model.flushPendingSaves()
        #expect(caseFiles().isEmpty)
        #expect(model.photoAnnotations(for: first).isEmpty)

        // A folder-map edit on a viewed photo writes only the folder map.
        let marker = AnalysisMapAnnotation(
            kind: .marker,
            geometry: .point(AnalysisGeoCoordinate(latitude: 59.91, longitude: 10.75)),
            text: "Folder marker"
        )
        model.setGlobalMapAnnotation(marker)
        await model.flushPendingSaves()
        #expect(caseFiles().isEmpty)

        model.open(first)
        try await waitForAnalysisState { model.loadState == .ready }
        #expect(model.globalMapAnnotations.map(\.id) == [marker.id])
        let annotation = AnalysisAnnotation(
            kind: .label, geometry: .anchor(.init(x: 0.3, y: 0.3)), text: "Edited"
        )
        model.setAnnotation(annotation)
        await model.flushPendingSaves()
        #expect(caseFiles().count == 1)
        #expect(model.photoAnnotations(for: first).map(\.id) == [annotation.id])

        let revision = try #require(model.currentRevision)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        guard case .exact(let persisted) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("The first edit must create the case")
            return
        }
        #expect(persisted.annotations.map(\.id) == [annotation.id])
        // The analyzer result held in memory is written with the case.
        #expect(persisted.analyzerRuns.map(\.status) == [.completed])

        // Leaving the edited photo keeps its rail badge and folder map.
        model.open(second)
        try await waitForAnalysisState { model.loadState == .ready }
        #expect(model.photoAnnotations(for: first).map(\.id) == [annotation.id])
        #expect(model.globalMapAnnotations.map(\.id) == [marker.id])
        #expect(caseFiles().count == 1)
    }

    @Test("Analyzer queued and running states are not written to an existing case")
    func analyzerProgressIsNotPersisted() async throws {
        let fixture = try AnalysisFixture(contents: "progress not persisted")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        try await repository.save(AnalysisCase.create(for: revision))
        let model = AnalysisWorkspaceModel(analyzers: [SuspendedAnalysisAnalyzer()])

        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }
        try await waitForAnalysisState { model.analysisRunner.runs.first?.status == .running }
        await model.flushPendingSaves()

        guard case .exact(let persisted) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("Expected the existing case")
            return
        }
        #expect(persisted.analyzerRuns.isEmpty)
        #expect(model.analysisCase?.analyzerRuns.first?.status == .running)
        model.cancelAnalyzer(SuspendedAnalysisAnalyzer().identifier)
        try await waitForAnalysisState { model.analysisRunner.runs.first?.status == .cancelled }
        await model.flushPendingSaves()
    }

    @Test("The case index picks up another writer's saves and deletions")
    func caseIndexSeesExternalWriters() async throws {
        let fixture = try AnalysisFixture(contents: "external writer source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let reader = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        let writer = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        var analysisCase = AnalysisCase.create(for: revision)
        analysisCase.title = "First"
        try await writer.save(analysisCase)
        guard case .exact(let initial) = await reader.loadMostRelevantCase(for: revision) else {
            Issue.record("Expected the written case")
            return
        }
        #expect(initial.title == "First")

        analysisCase.title = "Second"
        try await writer.save(analysisCase)
        guard case .exact(let updated) = await reader.loadMostRelevantCase(for: revision) else {
            Issue.record("Expected the rewritten case")
            return
        }
        #expect(updated.title == "Second")

        try FileManager.default.removeItem(at: fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
            .appendingPathComponent("\(analysisCase.id.uuidString.lowercased()).analysis.json"))
        #expect(await reader.loadMostRelevantCase(for: revision) == AnalysisCaseMatch.none)
        #expect(await reader.loadAllCases().isEmpty)
    }

    @Test("switching tabs on a merely viewed photo writes no case file")
    @MainActor
    func tabSwitchDoesNotCreateCase() async throws {
        let fixture = try AnalysisFixture(contents: "tab switch only")
        defer { fixture.remove() }
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        let model = AnalysisWorkspaceModel(analyzers: [])
        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }
        let revision = try #require(model.currentRevision)

        model.selectWorkspaceMode(.osint)
        await model.flushPendingSaves()
        #expect(model.workspaceMode == .osint)
        #expect(await repository.loadMostRelevantCase(for: revision) == AnalysisCaseMatch.none)
    }

    @Test("pasting into the open photo while it loads is refused")
    @MainActor
    func pasteIntoLoadingPhotoIsRefused() async throws {
        let fixture = try AnalysisFixture(contents: "paste while loading")
        defer { fixture.remove() }
        let gate = AnalysisRepositoryConstructionGate()
        defer { Task { await gate.open() } }
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        let model = AnalysisWorkspaceModel(analyzers: [], repositoryFactory: { _ in
            await gate.wait()
            return repository
        })
        let image = ImageFile(url: fixture.fileURL)
        model.open(image)
        #expect(model.loadState == .loading)
        let annotation = AnalysisAnnotation(
            kind: .line,
            geometry: .segment(
                start: AnalysisNormalizedPoint(x: 0.1, y: 0.1),
                end: AnalysisNormalizedPoint(x: 0.5, y: 0.5)
            )
        )
        await #expect(throws: AnalysisAnnotationPasteError.self) {
            try await model.pastePhotoAnnotations([annotation], to: image)
        }
    }

    @Test("a superseded repository construction cannot replace the same-source workspace", arguments: [false, true])
    @MainActor
    func supersededRepositoryConstruction(failsAfterRelease: Bool) async throws {
        let fixture = try AnalysisFixture(contents: "workspace construction source")
        defer { fixture.remove() }
        let abandonedRoot = fixture.directoryURL.appendingPathComponent("abandoned", isDirectory: true)
        let abandonedRepository = try await AnalysisCaseRepository.open(sourceFolderURL: abandonedRoot)
        let activeRepository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        let gate = AnalysisRepositoryConstructionGate()
        defer { Task { await gate.open() } }
        var constructions = 0
        var firstConstructionReturned = false
        let model = AnalysisWorkspaceModel(analyzers: [], repositoryFactory: { _ in
            constructions += 1
            if constructions == 1 {
                await gate.wait()
                firstConstructionReturned = true
                if failsAfterRelease { throw AnalysisTestTimeout.timedOut }
                return abandonedRepository
            }
            return activeRepository
        })
        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { constructions == 1 }
        #expect(model.loadState == .loading)
        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }
        let revision = try #require(model.currentRevision)
        let caseID = try #require(model.analysisCase?.id)

        await gate.open()
        try await waitForAnalysisState { firstConstructionReturned }
        // A tab switch alone never creates a case file; a real edit does.
        model.setObservation(AnalysisObservation(title: "Note", note: "Persist the case"))
        model.selectWorkspaceMode(.osint)
        await model.flushPendingSaves()

        #expect(model.loadState == .ready)
        #expect(model.analysisCase?.id == caseID)
        guard case .exact(let persisted) = await activeRepository.loadMostRelevantCase(for: revision) else {
            Issue.record("The active workspace must retain its prepared repository")
            return
        }
        #expect(persisted.workspaceMode == .osint)
        #expect(!FileManager.default.fileExists(atPath: abandonedRoot.path))
    }

    @Test("photo annotation lookup stays cached after a presented folder symlink disappears")
    func photoAnnotationLookupUsesPublishedCaseIndex() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "apa-analysis-presentation-index-\(UUID().uuidString)",
            isDirectory: true
        )
        let sourceFolder = root.appendingPathComponent("source", isDirectory: true)
        let presentedFolder = root.appendingPathComponent("presented", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: presentedFolder,
            withDestinationURL: sourceFolder
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let openedSource = sourceFolder.appendingPathComponent("opened.jpg")
        let annotatedSource = sourceFolder.appendingPathComponent("annotated.jpg")
        try Data("opened source".utf8).write(to: openedSource)
        try Data("annotated source".utf8).write(to: annotatedSource)

        let annotation = AnalysisAnnotation(
            kind: .label,
            geometry: .anchor(AnalysisNormalizedPoint(x: 0.4, y: 0.6)),
            text: "Cached annotation"
        )
        let annotatedRevision = try await SourceImageRevision.capture(at: annotatedSource)
        var annotatedCase = AnalysisCase.create(for: annotatedRevision, appBuild: "test")
        annotatedCase.setAnnotation(annotation)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: sourceFolder)
        try await repository.save(annotatedCase)

        let presentedOpened = presentedFolder.appendingPathComponent("opened.jpg")
        let presentedAnnotated = ImageFile(
            url: presentedFolder.appendingPathComponent("annotated.jpg")
        )
        let model = AnalysisWorkspaceModel(analyzers: [])
        model.open(ImageFile(url: presentedOpened))
        try await waitForAnalysisState { model.loadState == .ready }

        #expect(model.photoAnnotations(for: presentedAnnotated).map(\.id) == [annotation.id])

        // The synchronous view lookup must use the immutable index published with the cases. If
        // it tries to resolve the presented path again, the removed symlink can no longer match
        // the canonical source URL stored by the repository.
        try FileManager.default.removeItem(at: presentedFolder)
        #expect(model.photoAnnotations(for: presentedAnnotated).map(\.id) == [annotation.id])
    }

    @Test("photo annotation source contract keeps SwiftUI lookup filesystem-free")
    func photoAnnotationLookupSourceContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/ViewModels/AnalysisWorkspaceModel.swift"
            ),
            encoding: .utf8
        )
        let lookupStart = try #require(source.range(
            of: "func photoAnnotations(for image: ImageFile)"
        ))
        let lookupEnd = try #require(source.range(
            of: "func pastePhotoAnnotations(",
            range: lookupStart.upperBound..<source.endIndex
        ))
        let lookup = source[lookupStart.lowerBound..<lookupEnd.lowerBound]

        #expect(lookup.contains("photoAnnotationCasesByPresentedURL"))
        #expect(!lookup.contains("resolvingSymlinksInPath"))
        #expect(!lookup.contains("resourceValues("))
        #expect(!lookup.contains("FileManager"))
    }

    @Test("repository surfaces a changed source instead of silently rebinding its case")
    func detectsChangedSource() async throws {
        let fixture = try AnalysisFixture(contents: "before")
        defer { fixture.remove() }
        let originalRevision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        let originalCase = AnalysisCase.create(for: originalRevision, appBuild: "test")
        try await repository.save(originalCase)

        try Data("different source bytes".utf8).write(to: fixture.fileURL)
        let currentRevision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let match = await repository.loadMostRelevantCase(for: currentRevision)

        guard case .sourceChanged(let reopened) = match else {
            Issue.record("Expected the previous case to be surfaced as source changed")
            return
        }
        #expect(reopened.id == originalCase.id)
        #expect(reopened.source.sha256 == originalCase.source.sha256)
        #expect(originalCase.source.relationship(to: currentRevision) == .sameFileChanged)
    }

    @Test("analysis entry resolves the last-clicked supported image inside a multi-selection")
    func resolvesLastClickedSelection() throws {
        let fixture = try AnalysisFixture(contents: "one")
        let secondURL = fixture.directoryURL.appendingPathComponent("second.jpg")
        try Data("two".utf8).write(to: secondURL)
        defer { fixture.remove() }
        let first = ImageFile(url: fixture.fileURL)
        let second = ImageFile(url: secondURL)

        let resolved = AnalysisSelectionResolver.image(
            images: [first, second],
            selectedURLs: [first.url, second.url],
            lastClickedURL: second.url
        )

        #expect(resolved?.url == second.url)
    }

    @Test("analysis entry requires a selected supported image")
    func rejectsMissingOrUnsupportedSelection() throws {
        let fixture = try AnalysisFixture(contents: "text", extension: "txt")
        defer { fixture.remove() }
        let file = ImageFile(url: fixture.fileURL)

        #expect(AnalysisSelectionResolver.image(
            images: [file],
            selectedURLs: [file.url],
            lastClickedURL: file.url
        ) == nil)
        #expect(AnalysisSelectionResolver.image(
            images: [file],
            selectedURLs: [],
            lastClickedURL: nil
        ) == nil)
    }

    @Test("analysis tab falls back to first visible then folder supported image when selection is empty")
    func preferredImageFallsBackToVisibleThenFolder() throws {
        let fixture = try AnalysisFixture(contents: "one")
        let textURL = fixture.directoryURL.appendingPathComponent("notes.txt")
        let secondURL = fixture.directoryURL.appendingPathComponent("second.jpg")
        try Data("notes".utf8).write(to: textURL)
        try Data("two".utf8).write(to: secondURL)
        defer { fixture.remove() }

        let note = ImageFile(url: textURL)
        let first = ImageFile(url: fixture.fileURL)
        let second = ImageFile(url: secondURL)

        // Selected supported image wins over visible/fallback order.
        #expect(AnalysisSelectionResolver.preferredImage(
            images: [note, first, second],
            visibleImages: [note, first],
            fallbackImages: [first, second],
            selectedURLs: [second.url],
            lastClickedURL: second.url
        )?.url == second.url)

        // With no selection, first visible supported image is chosen (skipping non-image files).
        #expect(AnalysisSelectionResolver.preferredImage(
            images: [note, first, second],
            visibleImages: [note, second],
            fallbackImages: [first, second],
            selectedURLs: [],
            lastClickedURL: nil
        )?.url == second.url)

        // When visible images are empty (e.g. active filter), falls back to folder images.
        #expect(AnalysisSelectionResolver.preferredImage(
            images: [note, first, second],
            visibleImages: [],
            fallbackImages: [first, second],
            selectedURLs: [],
            lastClickedURL: nil
        )?.url == first.url)

        // When folder has no supported images at all, returns nil.
        #expect(AnalysisSelectionResolver.preferredImage(
            images: [note],
            visibleImages: [note],
            fallbackImages: [],
            selectedURLs: [],
            lastClickedURL: nil
        ) == nil)
    }

    @Test("clearForEmptySelection resets a clean loaded workspace to idle")
    @MainActor
    func clearForEmptySelectionResetsCleanWorkspace() async throws {
        let fixture = try AnalysisFixture(contents: "source bytes")
        defer { fixture.remove() }

        let model = AnalysisWorkspaceModel(analyzers: [])
        model.open(ImageFile(url: fixture.fileURL))
        for _ in 0..<200 where model.loadState != .ready {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.loadState == .ready)
        #expect(model.sourceURL == fixture.fileURL)

        model.clearForEmptySelection()
        #expect(model.loadState == .idle)
        #expect(model.sourceURL == nil)
        #expect(model.analysisCase == nil)
    }

    @Test("version one shell cases migrate with empty analyzer and annotation collections")
    func migratesVersionOneCase() async throws {
        let fixture = try AnalysisFixture(contents: "legacy source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let analysisCase = AnalysisCase.create(for: revision, appBuild: "test")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var object = try #require(
            JSONSerialization.jsonObject(with: encoder.encode(analysisCase)) as? [String: Any]
        )
        object["schemaVersion"] = 1
        object["analyzerRuns"] = nil

        let caseDirectory = fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
        try FileManager.default.createDirectory(
            at: caseDirectory,
            withIntermediateDirectories: true
        )
        let caseURL = caseDirectory.appendingPathComponent(
            "\(analysisCase.id.uuidString.lowercased()).analysis.json"
        )
        try JSONSerialization.data(withJSONObject: object).write(to: caseURL)

        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        let match = await repository.loadMostRelevantCase(for: revision)
        guard case .exact(let migrated) = match else {
            Issue.record("Expected the version one case to migrate")
            return
        }
        #expect(migrated.schemaVersion == AnalysisCase.currentSchemaVersion)
        #expect(migrated.analyzerRuns.isEmpty)
        #expect(migrated.annotations.isEmpty)
        #expect(migrated.timestampEvidence.isEmpty)
    }

    @Test("version two analyzer cases migrate with an empty annotation collection")
    func migratesVersionTwoCase() async throws {
        let fixture = try AnalysisFixture(contents: "version two source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let analysisCase = AnalysisCase.create(for: revision, appBuild: "test")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var object = try #require(
            JSONSerialization.jsonObject(with: encoder.encode(analysisCase)) as? [String: Any]
        )
        object["schemaVersion"] = 2
        object["annotations"] = nil

        let caseDirectory = fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
        try FileManager.default.createDirectory(
            at: caseDirectory,
            withIntermediateDirectories: true
        )
        let caseURL = caseDirectory.appendingPathComponent(
            "\(analysisCase.id.uuidString.lowercased()).analysis.json"
        )
        try JSONSerialization.data(withJSONObject: object).write(to: caseURL)

        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        let match = await repository.loadMostRelevantCase(for: revision)
        guard case .exact(let migrated) = match else {
            Issue.record("Expected the version two case to migrate")
            return
        }
        #expect(migrated.schemaVersion == AnalysisCase.currentSchemaVersion)
        #expect(migrated.analyzerRuns == analysisCase.analyzerRuns)
        #expect(migrated.annotations.isEmpty)
        #expect(migrated.timestampEvidence.isEmpty)
    }

    @Test("version three annotation cases migrate without inventing calibration")
    func migratesVersionThreeCase() async throws {
        let fixture = try AnalysisFixture(contents: "version three source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        var analysisCase = AnalysisCase.create(for: revision, appBuild: "test")
        analysisCase.setAnnotation(AnalysisAnnotation(
            kind: .distance,
            geometry: .segment(
                start: AnalysisNormalizedPoint(x: 0.1, y: 0.2),
                end: AnalysisNormalizedPoint(x: 0.8, y: 0.7)
            )
        ))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var object = try #require(
            JSONSerialization.jsonObject(with: encoder.encode(analysisCase)) as? [String: Any]
        )
        object["schemaVersion"] = 3

        let caseDirectory = fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
        try FileManager.default.createDirectory(
            at: caseDirectory,
            withIntermediateDirectories: true
        )
        let caseURL = caseDirectory.appendingPathComponent(
            "\(analysisCase.id.uuidString.lowercased()).analysis.json"
        )
        try JSONSerialization.data(withJSONObject: object).write(to: caseURL)

        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        let match = await repository.loadMostRelevantCase(for: revision)
        guard case .exact(let migrated) = match else {
            Issue.record("Expected the version three case to migrate")
            return
        }
        #expect(migrated.schemaVersion == AnalysisCase.currentSchemaVersion)
        #expect(migrated.annotations.count == 1)
        #expect(migrated.annotations.first?.measurementCalibration == nil)
        #expect(migrated.timestampEvidence.isEmpty)
        try migrated.validateForPersistence()
    }

    @Test("version four markup cases migrate with an empty timestamp evidence collection")
    func migratesVersionFourCase() async throws {
        let fixture = try AnalysisFixture(contents: "version four source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        var analysisCase = AnalysisCase.create(for: revision, appBuild: "test")
        analysisCase.setAnnotation(AnalysisAnnotation(
            kind: .rectangle,
            geometry: .bounds(AnalysisNormalizedBounds(
                minimum: AnalysisNormalizedPoint(x: 0.1, y: 0.2),
                maximum: AnalysisNormalizedPoint(x: 0.7, y: 0.8)
            ))
        ))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var object = try #require(
            JSONSerialization.jsonObject(with: encoder.encode(analysisCase)) as? [String: Any]
        )
        object["schemaVersion"] = 4
        object["timestampEvidence"] = nil

        let caseDirectory = fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
        try FileManager.default.createDirectory(
            at: caseDirectory,
            withIntermediateDirectories: true
        )
        let caseURL = caseDirectory.appendingPathComponent(
            "\(analysisCase.id.uuidString.lowercased()).analysis.json"
        )
        try JSONSerialization.data(withJSONObject: object).write(to: caseURL)

        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        let match = await repository.loadMostRelevantCase(for: revision)
        guard case .exact(let migrated) = match else {
            Issue.record("Expected the version four case to migrate")
            return
        }
        #expect(migrated.schemaVersion == AnalysisCase.currentSchemaVersion)
        #expect(migrated.annotations.map(\.id) == analysisCase.annotations.map(\.id))
        #expect(migrated.annotations.map(\.kind) == analysisCase.annotations.map(\.kind))
        #expect(migrated.annotations.map(\.geometry) == analysisCase.annotations.map(\.geometry))
        #expect(migrated.timestampEvidence.isEmpty)
        try migrated.validateForPersistence()
    }

    @Test("user-entered timestamp evidence persists without changing the source")
    func timestampEvidenceRoundTrip() async throws {
        let fixture = try AnalysisFixture(contents: "timeline source")
        defer { fixture.remove() }
        let before = try Data(contentsOf: fixture.fileURL)
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        var analysisCase = AnalysisCase.create(
            for: revision,
            appBuild: "test",
            now: Date(timeIntervalSince1970: 1)
        )
        let evidence = AnalysisTimestampEvidence(
            kind: .observation,
            title: "Clock visible in frame",
            value: AnalysisTimestampValue(
                year: 2026,
                month: 7,
                day: 30,
                hour: 19,
                minute: 42,
                precision: .minute,
                utcOffsetMinutes: nil
            ),
            source: .userEntered,
            sourceDetail: "Entered in this analysis case",
            now: Date(timeIntervalSince1970: 2)
        )
        analysisCase.setTimestampEvidence(evidence, now: Date(timeIntervalSince1970: 3))

        try await repository.save(analysisCase)
        guard case .exact(let reopened) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("Expected timestamp evidence to reopen")
            return
        }
        #expect(reopened.timestampEvidence.count == 1)
        #expect(reopened.timestampEvidence.first?.title == "Clock visible in frame")
        #expect(reopened.timestampEvidence.first?.value.timezoneKnown == false)
        #expect(reopened.timestampEvidence.first?.value.precision == .minute)
        #expect(try Data(contentsOf: fixture.fileURL) == before)
    }

    @Test("untimed observations persist without changing the source")
    func observationRoundTrip() async throws {
        let fixture = try AnalysisFixture(contents: "untimed observation source")
        defer { fixture.remove() }
        let before = try Data(contentsOf: fixture.fileURL)
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        var analysisCase = AnalysisCase.create(
            for: revision,
            appBuild: "test",
            now: Date(timeIntervalSince1970: 1)
        )
        let observation = AnalysisObservation(
            title: "Lighting",
            note: "The north-facing windows appear illuminated, but no reliable time is visible.",
            now: Date(timeIntervalSince1970: 2)
        )
        analysisCase.setObservation(observation, now: Date(timeIntervalSince1970: 3))

        try await repository.save(analysisCase)
        guard case .exact(let reopened) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("Expected the untimed observation to reopen")
            return
        }
        #expect(reopened.observations == [observation].map {
            var updated = $0
            updated.markUpdated(now: Date(timeIntervalSince1970: 3))
            return updated
        })
        #expect(try Data(contentsOf: fixture.fileURL) == before)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.fileURL.deletingPathExtension().appendingPathExtension("xmp").path
        ))
    }

    @Test("version five timeline cases migrate with a default map state")
    func migratesVersionFiveCase() async throws {
        let fixture = try AnalysisFixture(contents: "version five source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let analysisCase = AnalysisCase.create(for: revision, appBuild: "test")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var object = try #require(
            JSONSerialization.jsonObject(with: encoder.encode(analysisCase)) as? [String: Any]
        )
        object["schemaVersion"] = 5
        object["mapState"] = nil

        let caseDirectory = fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
        try FileManager.default.createDirectory(
            at: caseDirectory,
            withIntermediateDirectories: true
        )
        let caseURL = caseDirectory.appendingPathComponent(
            "\(analysisCase.id.uuidString.lowercased()).analysis.json"
        )
        try JSONSerialization.data(withJSONObject: object).write(to: caseURL)

        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        guard case .exact(let migrated) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("Expected the version five case to migrate")
            return
        }
        #expect(migrated.schemaVersion == AnalysisCase.currentSchemaVersion)
        #expect(migrated.timestampEvidence == analysisCase.timestampEvidence)
        #expect(migrated.mapState == AnalysisMapState())
        try migrated.validateForPersistence()
    }

    @Test("map viewport and investigator location persist without writing image GPS")
    func mapEvidenceRoundTripDoesNotWriteSource() async throws {
        let fixture = try AnalysisFixture(contents: "map evidence source")
        defer { fixture.remove() }
        let before = try Data(contentsOf: fixture.fileURL)
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        var analysisCase = AnalysisCase.create(
            for: revision,
            appBuild: "test",
            now: Date(timeIntervalSince1970: 1)
        )
        analysisCase.setMapStyle(.satellite, now: Date(timeIntervalSince1970: 2))
        analysisCase.setMapTrafficVisible(true, now: Date(timeIntervalSince1970: 2))
        analysisCase.setMap3DContentVisible(true, now: Date(timeIntervalSince1970: 2))
        analysisCase.setMapViewport(AnalysisMapViewport(
            center: AnalysisGeoCoordinate(latitude: 59.9139, longitude: 10.7522),
            latitudeDelta: 0.05,
            longitudeDelta: 0.06,
            cameraDistance: 4_500,
            heading: 32,
            pitch: 55
        ), now: Date(timeIntervalSince1970: 3))
        analysisCase.setInvestigationLocation(AnalysisLocationEvidence(
            coordinate: AnalysisGeoCoordinate(latitude: 59.911, longitude: 10.75),
            source: .placeSearch,
            sourceDetail: "Oslo, Norway",
            placeName: "Oslo",
            placeNameSource: .placeSearch,
            now: Date(timeIntervalSince1970: 3)
        ), now: Date(timeIntervalSince1970: 4))

        try await repository.save(analysisCase)
        guard case .exact(let reopened) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("Expected map evidence to reopen")
            return
        }
        #expect(reopened.mapState.style == .satellite)
        #expect(reopened.mapState.showsTraffic)
        #expect(reopened.mapState.shows3DContent)
        #expect(reopened.mapState.viewport?.center.latitude == 59.9139)
        #expect(reopened.mapState.viewport?.cameraDistance == 4_500)
        #expect(reopened.mapState.viewport?.heading == 32)
        #expect(reopened.mapState.viewport?.pitch == 55)
        #expect(reopened.mapState.investigationLocation?.source == .placeSearch)
        #expect(reopened.mapState.investigationLocation?.placeName == "Oslo")
        #expect(try Data(contentsOf: fixture.fileURL) == before)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.fileURL.deletingPathExtension().appendingPathExtension("xmp").path
        ))
    }

    @Test("solar overlay round-trips frozen inputs without modifying source media")
    func solarOverlayRoundTripDoesNotWriteSource() async throws {
        let fixture = try AnalysisFixture(contents: "solar overlay source")
        defer { fixture.remove() }
        let sourceBytes = try Data(contentsOf: fixture.fileURL)
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        let evidenceID = UUID()
        let overlay = makeSolarOverlay(linkedTimestampEvidenceID: evidenceID)
        var analysisCase = AnalysisCase.create(
            for: revision,
            appBuild: "test",
            now: Date(timeIntervalSince1970: 1)
        )

        analysisCase.setSolarOverlay(overlay, now: Date(timeIntervalSince1970: 2))
        try analysisCase.validateForPersistence()
        try await repository.save(analysisCase)

        guard case .exact(let reopened) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("Expected the solar overlay case to reopen")
            return
        }
        #expect(reopened.mapState.solarOverlay == overlay)
        #expect(reopened.mapState.solarOverlay?.linkedTimestampEvidenceID == evidenceID)
        #expect(reopened.timestampEvidence.isEmpty)
        #expect(try Data(contentsOf: fixture.fileURL) == sourceBytes)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.fileURL.deletingPathExtension().appendingPathExtension("xmp").path
        ))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.directoryURL.appendingPathComponent(".photo_metadata").path
        ))
    }

    @Test("version eight cases migrate with solar overlay disabled")
    func migratesVersionEightCaseWithSolarDisabled() async throws {
        let fixture = try AnalysisFixture(contents: "version eight solar source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        var analysisCase = AnalysisCase.create(for: revision, appBuild: "test")
        analysisCase.setSolarOverlay(makeSolarOverlay())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var object = try #require(
            JSONSerialization.jsonObject(with: encoder.encode(analysisCase)) as? [String: Any]
        )
        object["schemaVersion"] = 8

        let caseDirectory = fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
        try FileManager.default.createDirectory(
            at: caseDirectory,
            withIntermediateDirectories: true
        )
        let caseURL = caseDirectory.appendingPathComponent(
            "\(analysisCase.id.uuidString.lowercased()).analysis.json"
        )
        try JSONSerialization.data(withJSONObject: object).write(to: caseURL)

        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        guard case .exact(let migrated) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("Expected the version eight case to migrate")
            return
        }
        #expect(migrated.schemaVersion == AnalysisCase.currentSchemaVersion)
        #expect(migrated.mapState.solarOverlay == nil)
        try migrated.validateForPersistence()
    }

    @Test("solar overlay validation requires an absolute minute-or-better timestamp")
    func rejectsInvalidSolarOverlayState() async throws {
        let fixture = try AnalysisFixture(contents: "invalid solar overlay source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        var analysisCase = AnalysisCase.create(for: revision, appBuild: "test")

        var unknownTimezone = makeSolarOverlay()
        unknownTimezone.timestamp.utcOffsetMinutes = nil
        analysisCase.mapState.solarOverlay = unknownTimezone
        #expect(throws: AnalysisCaseValidationError.invalidMapState) {
            try analysisCase.validateForPersistence()
        }

        var dayOnly = makeSolarOverlay()
        dayOnly.timestamp = AnalysisTimestampValue(
            year: 2026,
            month: 8,
            day: 19,
            precision: .day,
            utcOffsetMinutes: 120
        )
        analysisCase.mapState.solarOverlay = dayOnly
        #expect(throws: AnalysisCaseValidationError.invalidMapState) {
            try analysisCase.validateForPersistence()
        }

        var invalidMinute = makeSolarOverlay()
        invalidMinute.timestamp.second = 1
        analysisCase.mapState.solarOverlay = invalidMinute
        #expect(throws: AnalysisCaseValidationError.invalidMapState) {
            try analysisCase.validateForPersistence()
        }
    }

    @Test("solar source eligibility rejects day-only and timezone-unknown timeline rows")
    func filtersSolarTimestampEvidence() {
        let eligible = AnalysisTimestampEvidence(
            kind: .capture,
            value: AnalysisTimestampValue(
                year: 2026,
                month: 8,
                day: 19,
                hour: 14,
                minute: 35,
                precision: .minute,
                utcOffsetMinutes: 120
            ),
            source: .embeddedMetadata,
            sourceDetail: "Timezone-qualified EXIF capture timestamp"
        )
        var timezoneUnknown = eligible
        timezoneUnknown.value.utcOffsetMinutes = nil
        var dayOnly = eligible
        dayOnly.value = AnalysisTimestampValue(
            year: 2026,
            month: 8,
            day: 19,
            precision: .day,
            utcOffsetMinutes: 120
        )
        var invalid = eligible
        invalid.value.minute = 75

        #expect(eligible.isEligibleForSolarPosition)
        #expect(!timezoneUnknown.isEligibleForSolarPosition)
        #expect(!dayOnly.isEligibleForSolarPosition)
        #expect(!invalid.isEligibleForSolarPosition)
        let fileModified = AnalysisTimestampEvidence(
            kind: .fileModification,
            value: eligible.value,
            source: .fileSystem,
            sourceDetail: "File-system modification time"
        )
        #expect(!fileModified.isEligibleForSolarPosition)
    }

    @Test("workspace persists and clears solar state but remains read-only for a changed source")
    func workspaceSolarMutationsRespectSourceChangedState() async throws {
        let fixture = try AnalysisFixture(contents: "workspace solar source")
        defer { fixture.remove() }
        let image = ImageFile(url: fixture.fileURL)
        let model = AnalysisWorkspaceModel(analyzers: [])
        let overlay = makeSolarOverlay()

        model.open(image)
        try await waitForAnalysisState { model.loadState == .ready }
        let originalRevision = try #require(model.currentRevision)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)

        model.setSolarOverlay(overlay)
        #expect(model.mapState.solarOverlay == overlay)
        try await waitForPersistedSolarOverlay(
            overlay,
            repository: repository,
            revision: originalRevision
        )

        model.clearSolarOverlay()
        #expect(model.mapState.solarOverlay == nil)
        try await waitForPersistedSolarOverlay(
            nil,
            repository: repository,
            revision: originalRevision
        )

        try Data("changed workspace solar source".utf8).write(to: fixture.fileURL)
        model.open(ImageFile(url: fixture.fileURL))
        try await waitForAnalysisState { model.loadState == .ready }
        #expect(model.sourceChanged)

        model.setSolarOverlay(overlay)
        #expect(model.mapState.solarOverlay == nil)
        guard case .exact(let persisted) = await repository.loadMostRelevantCase(
            for: originalRevision
        ) else {
            Issue.record("Expected the unchanged persisted source revision")
            return
        }
        #expect(persisted.mapState.solarOverlay == nil)
    }

    @MainActor
    @Test("rename quiescence prevents a stale analysis writer from restoring the old path hint")
    func renameQuiescencePreventsStalePathWriter() async throws {
        let fixture = try AnalysisFixture(contents: "rename quiescence source")
        defer { fixture.remove() }
        let source = fixture.fileURL
        let destination = fixture.directoryURL.appendingPathComponent("renamed.jpg")
        let model = AnalysisWorkspaceModel(analyzers: [])
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)

        model.open(ImageFile(url: source))
        try await waitForAnalysisState { model.loadState == .ready }
        let revision = try #require(model.currentRevision)

        // A tab switch alone never creates a case file; a real edit does.
        model.setObservation(AnalysisObservation(title: "Note", note: "Persist the case"))
        model.selectWorkspaceMode(.osint)
        try await model.beginRenameQuiescence(in: fixture.directoryURL)

        guard case .exact(let flushedBeforeRename) = await repository.loadMostRelevantCase(
            for: revision
        ) else {
            Issue.record("Expected the durable pre-rename case")
            return
        }
        #expect(flushedBeforeRename.workspaceMode == .osint)
        #expect(flushedBeforeRename.source.canonicalURL == source)

        model.selectWorkspaceMode(.pixelAnalysis)
        guard case .exact(let heldBeforeRename) = await repository.loadMostRelevantCase(
            for: revision
        ) else {
            Issue.record("Expected the durable case while persistence is gated")
            return
        }
        #expect(heldBeforeRename.workspaceMode == .osint)
        #expect(heldBeforeRename.source.canonicalURL == source)

        try FileManager.default.moveItem(at: source, to: destination)
        try await model.finishRenameQuiescence(using: [
            .init(sourceURL: source, destinationURL: destination),
        ])

        let renamedRevision = try await SourceImageRevision.capture(at: destination)
        guard case .exact(let afterRename) = await repository.loadMostRelevantCase(
            for: renamedRevision
        ) else {
            Issue.record("Expected the case after rename")
            return
        }
        #expect(afterRename.workspaceMode == .pixelAnalysis)
        #expect(afterRename.source.canonicalURL == destination)

        model.selectWorkspaceMode(.osint)
        await model.flushPendingSaves()
        guard case .exact(let afterLaterSave) = await repository.loadMostRelevantCase(
            for: renamedRevision
        ) else {
            Issue.record("Expected the case after reopening persistence")
            return
        }
        #expect(afterLaterSave.workspaceMode == .osint)
        #expect(afterLaterSave.source.canonicalURL == destination)
    }

    @Test("legacy map state defaults 3D content to off")
    func legacyMapStateDefaults3DContentToOff() throws {
        let encoder = JSONEncoder()
        var object = try #require(
            JSONSerialization.jsonObject(with: encoder.encode(AnalysisMapState()))
                as? [String: Any]
        )
        object.removeValue(forKey: "shows3DContent")

        let legacyData = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(AnalysisMapState.self, from: legacyData)

        #expect(!decoded.shows3DContent)
    }

    @Test("embedded GPS promotion keeps explicit provenance")
    func embeddedGPSLocationEvidenceRoundTrip() throws {
        let evidence = AnalysisLocationEvidence(
            coordinate: AnalysisGeoCoordinate(latitude: 59.9139, longitude: 10.7522),
            source: .embeddedGPS,
            sourceDetail: "Promoted from the analyzed source's embedded GPS metadata",
            now: Date(timeIntervalSince1970: 1)
        )

        #expect(evidence.validate())
        let encoded = try JSONEncoder().encode(evidence)
        let decoded = try JSONDecoder().decode(AnalysisLocationEvidence.self, from: encoded)
        #expect(decoded == evidence)
        #expect(decoded.source.displayName == "Embedded GPS")
    }

    @Test("legacy map camera data defaults to a level north-facing viewport")
    func decodesLegacyMapViewportCameraDefaults() throws {
        let data = Data(#"{"center":{"latitude":59.9139,"longitude":10.7522},"latitudeDelta":0.05,"longitudeDelta":0.06}"#.utf8)
        let viewport = try JSONDecoder().decode(AnalysisMapViewport.self, from: data)

        #expect(viewport.cameraDistance == nil)
        #expect(viewport.heading == 0)
        #expect(viewport.pitch == 0)
        #expect(viewport.isValid)
    }

    @Test("all live map styles and external map links preserve coordinates")
    func mapStylesAndExternalLinkRoundTrip() throws {
        let styles = AnalysisMapStyle.allCases
        let encoded = try JSONEncoder().encode(styles)
        #expect(try JSONDecoder().decode([AnalysisMapStyle].self, from: encoded) == styles)

        let coordinate = AnalysisGeoCoordinate(latitude: 59.9139, longitude: 10.7522)
        let url = try #require(AnalysisExternalMapLinks.googleMapsURL(for: coordinate))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.host == "www.google.com")
        #expect(components.path == "/maps/search/")
        #expect(components.queryItems?.first(where: { $0.name == "api" })?.value == "1")
        #expect(components.queryItems?.first(where: { $0.name == "query" })?.value
            == "59.91390000,10.75220000")

        let lookAroundURL = try #require(
            AnalysisExternalMapLinks.appleLookAroundURL(for: coordinate)
        )
        let lookAroundComponents = try #require(
            URLComponents(url: lookAroundURL, resolvingAgainstBaseURL: false)
        )
        #expect(lookAroundComponents.host == "maps.apple.com")
        #expect(lookAroundComponents.path == "/look-around")
        #expect(lookAroundComponents.queryItems?.first(where: { $0.name == "coordinate" })?.value
            == "59.91390000,10.75220000")
    }

    @Test("version six map evidence migrates with an empty map annotation collection")
    func migratesVersionSixCase() async throws {
        let fixture = try AnalysisFixture(contents: "version six map source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        var analysisCase = AnalysisCase.create(for: revision, appBuild: "test")
        analysisCase.setMapViewport(AnalysisMapViewport(
            center: AnalysisGeoCoordinate(latitude: 59.9139, longitude: 10.7522),
            latitudeDelta: 0.05,
            longitudeDelta: 0.06
        ))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var object = try #require(
            JSONSerialization.jsonObject(with: encoder.encode(analysisCase)) as? [String: Any]
        )
        object["schemaVersion"] = 6
        var legacyMapState = try #require(object["mapState"] as? [String: Any])
        legacyMapState["annotations"] = nil
        object["mapState"] = legacyMapState

        let caseDirectory = fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
        try FileManager.default.createDirectory(
            at: caseDirectory,
            withIntermediateDirectories: true
        )
        let caseURL = caseDirectory.appendingPathComponent(
            "\(analysisCase.id.uuidString.lowercased()).analysis.json"
        )
        try JSONSerialization.data(withJSONObject: object).write(to: caseURL)

        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        guard case .exact(let migrated) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("Expected the version six case to migrate")
            return
        }
        #expect(migrated.schemaVersion == AnalysisCase.currentSchemaVersion)
        #expect(migrated.mapState.viewport == analysisCase.mapState.viewport)
        #expect(migrated.mapState.annotations.isEmpty)
        try migrated.validateForPersistence()
    }

    @Test("version seven map-markup cases migrate with empty untimed observations")
    func migratesVersionSevenCase() async throws {
        let fixture = try AnalysisFixture(contents: "version seven map markup source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        var analysisCase = AnalysisCase.create(for: revision, appBuild: "test")
        analysisCase.setMapAnnotation(AnalysisMapAnnotation(
            kind: .marker,
            geometry: .point(AnalysisGeoCoordinate(latitude: 59.9139, longitude: 10.7522))
        ))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var object = try #require(
            JSONSerialization.jsonObject(with: encoder.encode(analysisCase)) as? [String: Any]
        )
        object["schemaVersion"] = 7
        object["observations"] = nil

        let caseDirectory = fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases", isDirectory: true)
        try FileManager.default.createDirectory(
            at: caseDirectory,
            withIntermediateDirectories: true
        )
        let caseURL = caseDirectory.appendingPathComponent(
            "\(analysisCase.id.uuidString.lowercased()).analysis.json"
        )
        try JSONSerialization.data(withJSONObject: object).write(to: caseURL)

        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        guard case .exact(let migrated) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("Expected the version seven case to migrate")
            return
        }
        #expect(migrated.schemaVersion == AnalysisCase.currentSchemaVersion)
        #expect(migrated.mapState.annotations.map(\.id) == analysisCase.mapState.annotations.map(\.id))
        #expect(migrated.mapState.annotations.map(\.kind) == analysisCase.mapState.annotations.map(\.kind))
        #expect(migrated.mapState.annotations.map(\.geometry) == analysisCase.mapState.annotations.map(\.geometry))
        #expect(migrated.observations.isEmpty)
        try migrated.validateForPersistence()
    }

    @Test("all map markup kinds and stable labeled-photo links persist without source writes")
    func mapAnnotationsRoundTripDoesNotWriteSource() async throws {
        let fixture = try AnalysisFixture(contents: "map markup source")
        defer { fixture.remove() }
        let before = try Data(contentsOf: fixture.fileURL)
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        var analysisCase = AnalysisCase.create(for: revision, appBuild: "test")
        let photoLabel = AnalysisAnnotation(
            kind: .rectangle,
            geometry: .bounds(AnalysisNormalizedBounds(
                minimum: AnalysisNormalizedPoint(x: 0.3, y: 0.4),
                maximum: AnalysisNormalizedPoint(x: 0.5, y: 0.7)
            )),
            text: "North entrance",
            note: "Stone doorway partially obscured by a tree"
        )
        analysisCase.setAnnotation(photoLabel)
        let oslo = AnalysisGeoCoordinate(latitude: 59.9139, longitude: 10.7522)
        let nearby = AnalysisGeoCoordinate(latitude: 59.918, longitude: 10.761)
        let polygon = [
            oslo,
            AnalysisGeoCoordinate(latitude: 59.914, longitude: 10.76),
            AnalysisGeoCoordinate(latitude: 59.919, longitude: 10.755),
        ]
        let annotations = [
            AnalysisMapAnnotation(kind: .marker, geometry: .point(oslo)),
            AnalysisMapAnnotation(
                kind: .line,
                geometry: .segment(start: oslo, end: nearby),
                isVisible: false
            ),
            AnalysisMapAnnotation(kind: .shape, geometry: .polygon(polygon)),
            AnalysisMapAnnotation(
                kind: .distance,
                geometry: .segment(start: oslo, end: nearby)
            ),
            AnalysisMapAnnotation(
                kind: .label,
                geometry: .point(nearby),
                text: "Camera position",
                linkedPhotoLabelID: photoLabel.id
            ),
        ]
        for annotation in annotations {
            analysisCase.setMapAnnotation(annotation)
        }

        try await repository.save(analysisCase)
        guard case .exact(let reopened) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("Expected map markup to reopen")
            return
        }
        #expect(reopened.mapState.annotations.map(\.kind) == annotations.map(\.kind))
        #expect(reopened.mapState.annotations[1].isVisible == false)
        #expect(reopened.mapState.annotations.last?.linkedPhotoLabelID == photoLabel.id)
        #expect(reopened.annotations.first?.note == photoLabel.note)
        #expect(try Data(contentsOf: fixture.fileURL) == before)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.fileURL.deletingPathExtension().appendingPathExtension("xmp").path
        ))
        try reopened.validateForPersistence()
    }

    @Test("folder map annotations link photo annotations from several image cases")
    func folderMapAnnotationsLinkAcrossCases() async throws {
        let fixture = try AnalysisFixture(contents: "first image")
        defer { fixture.remove() }
        let secondURL = fixture.directoryURL.appendingPathComponent("second.jpg")
        try Data("second image".utf8).write(to: secondURL)
        let firstBytes = try Data(contentsOf: fixture.fileURL)
        let secondBytes = try Data(contentsOf: secondURL)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)

        var firstCase = AnalysisCase.create(
            for: try await SourceImageRevision.capture(at: fixture.fileURL),
            appBuild: "test"
        )
        var secondCase = AnalysisCase.create(
            for: try await SourceImageRevision.capture(at: secondURL),
            appBuild: "test"
        )
        let firstPhotoAnnotation = AnalysisAnnotation(
            kind: .rectangle,
            geometry: .bounds(AnalysisNormalizedBounds(
                minimum: AnalysisNormalizedPoint(x: 0.1, y: 0.2),
                maximum: AnalysisNormalizedPoint(x: 0.3, y: 0.5)
            )),
            text: "West facade"
        )
        let secondPhotoAnnotation = AnalysisAnnotation(
            kind: .polygon,
            geometry: .polygon([
                AnalysisNormalizedPoint(x: 0.4, y: 0.2),
                AnalysisNormalizedPoint(x: 0.7, y: 0.3),
                AnalysisNormalizedPoint(x: 0.6, y: 0.7),
            ]),
            text: "Same building from the south"
        )
        firstCase.setAnnotation(firstPhotoAnnotation)
        secondCase.setAnnotation(secondPhotoAnnotation)
        try await repository.save(firstCase)
        try await repository.save(secondCase)

        let sharedMarker = AnalysisMapAnnotation(
            kind: .marker,
            geometry: .point(AnalysisGeoCoordinate(latitude: 59.9139, longitude: 10.7522)),
            text: "Shared landmark"
        )
        var folderDocument = AnalysisFolderMapDocument.create()
        folderDocument.setAnnotation(AnalysisGlobalMapAnnotation(
            annotation: sharedMarker,
            photoAnnotationReferences: [
                AnalysisPhotoAnnotationReference(
                    caseID: firstCase.id,
                    annotationID: firstPhotoAnnotation.id
                ),
                AnalysisPhotoAnnotationReference(
                    caseID: secondCase.id,
                    annotationID: secondPhotoAnnotation.id
                ),
            ]
        ))
        try await repository.saveFolderMapDocument(folderDocument)

        let reopened = await repository.loadFolderMapDocument()
        #expect(reopened.annotations.count == 1)
        #expect(reopened.annotations.first?.id == sharedMarker.id)
        #expect(reopened.annotations.first?.annotation.kind == sharedMarker.kind)
        #expect(reopened.annotations.first?.annotation.geometry == sharedMarker.geometry)
        #expect(reopened.annotations.first?.annotation.text == sharedMarker.text)
        #expect(reopened.annotations.first?.photoAnnotationReferences.count == 2)
        #expect(Set(reopened.annotations.first?.photoAnnotationReferences ?? []) == Set([
            AnalysisPhotoAnnotationReference(
                caseID: firstCase.id,
                annotationID: firstPhotoAnnotation.id
            ),
            AnalysisPhotoAnnotationReference(
                caseID: secondCase.id,
                annotationID: secondPhotoAnnotation.id
            ),
        ]))
        #expect(firstCase.mapState.annotations.isEmpty)
        #expect(secondCase.mapState.annotations.isEmpty)
        #expect(try Data(contentsOf: fixture.fileURL) == firstBytes)
        #expect(try Data(contentsOf: secondURL) == secondBytes)
        try reopened.validateForPersistence()
    }

    @Test("folder map links are unique and independently removable")
    func folderMapAnnotationLinksAreManyToMany() {
        let firstReference = AnalysisPhotoAnnotationReference(
            caseID: UUID(),
            annotationID: UUID()
        )
        let secondReference = AnalysisPhotoAnnotationReference(
            caseID: UUID(),
            annotationID: UUID()
        )
        var annotation = AnalysisGlobalMapAnnotation(
            annotation: AnalysisMapAnnotation(
                kind: .marker,
                geometry: .point(AnalysisGeoCoordinate(latitude: 1, longitude: 2))
            )
        )

        let addedFirst = annotation.setPhotoAnnotationLinked(firstReference, isLinked: true)
        let rejectedDuplicate = annotation.setPhotoAnnotationLinked(firstReference, isLinked: true)
        let addedSecond = annotation.setPhotoAnnotationLinked(secondReference, isLinked: true)
        #expect(addedFirst)
        #expect(!rejectedDuplicate)
        #expect(addedSecond)
        #expect(annotation.photoAnnotationReferences == [firstReference, secondReference])
        #expect(annotation.isLinked(to: firstReference))
        #expect(annotation.isLinked(to: secondReference))
        let removedFirst = annotation.setPhotoAnnotationLinked(firstReference, isLinked: false)
        #expect(removedFirst)
        #expect(annotation.photoAnnotationReferences == [secondReference])
        #expect(!annotation.isLinked(to: firstReference))
        #expect(annotation.isLinked(to: secondReference))
        #expect(annotation.validate())
    }

    @Test("map markup rejects mismatched geometry, empty labels, and duplicate IDs")
    func rejectsInvalidMapAnnotations() async throws {
        let fixture = try AnalysisFixture(contents: "invalid map markup source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let coordinate = AnalysisGeoCoordinate(latitude: 59.9139, longitude: 10.7522)
        let invalid = AnalysisMapAnnotation(
            kind: .label,
            geometry: .segment(start: coordinate, end: AnalysisGeoCoordinate(
                latitude: 59.92,
                longitude: 10.76
            )),
            text: ""
        )
        var analysisCase = AnalysisCase.create(for: revision, appBuild: "test")
        analysisCase.mapState.annotations = [invalid]
        #expect(throws: AnalysisCaseValidationError.invalidMapState) {
            try analysisCase.validateForPersistence()
        }

        let valid = AnalysisMapAnnotation(kind: .marker, geometry: .point(coordinate))
        analysisCase.mapState.annotations = [valid, valid]
        #expect(throws: AnalysisCaseValidationError.invalidMapState) {
            try analysisCase.validateForPersistence()
        }
    }

    @Test("map distance uses geographic coordinates and formats useful units")
    func mapDistanceMeasurement() throws {
        let annotation = AnalysisMapAnnotation(
            kind: .distance,
            geometry: .segment(
                start: AnalysisGeoCoordinate(latitude: 0, longitude: 0),
                end: AnalysisGeoCoordinate(latitude: 1, longitude: 0)
            )
        )
        let measurement = try #require(AnalysisMapDistanceMeasurement(annotation: annotation))
        #expect(abs(measurement.meters - 111_195) < 100)
        #expect(measurement.formatted.contains("km"))
    }

    @Test("map annotation history is bounded and independent")
    func mapAnnotationUndoRedoTransactions() {
        let marker = AnalysisMapAnnotation(
            kind: .marker,
            geometry: .point(AnalysisGeoCoordinate(latitude: 59.9, longitude: 10.7))
        )
        let label = AnalysisMapAnnotation(
            kind: .label,
            geometry: .point(AnalysisGeoCoordinate(latitude: 59.91, longitude: 10.71)),
            text: "Label"
        )
        var history = AnalysisMapAnnotationUndoHistory(maximumTransactionCount: 2)
        history.record(before: [], after: [marker], actionName: "Add Marker")
        history.record(before: [marker], after: [marker, label], actionName: "Add Label")

        #expect(history.undoActionName == "Add Label")
        #expect(history.undo() == [marker])
        #expect(history.redo() == [marker, label])
        #expect(history.undo() == [marker])
        history.record(before: [marker], after: [], actionName: "Delete Marker")
        #expect(!history.canRedo)
        #expect(history.undo() == [marker])
        #expect(history.undo() == [])
        #expect(history.undo() == nil)
    }

    @Test("map state validation rejects invalid coordinates and viewports")
    func rejectsInvalidMapState() async throws {
        let fixture = try AnalysisFixture(contents: "invalid map source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        var analysisCase = AnalysisCase.create(for: revision, appBuild: "test")
        analysisCase.mapState.viewport = AnalysisMapViewport(
            center: AnalysisGeoCoordinate(latitude: 91, longitude: 10),
            latitudeDelta: 0,
            longitudeDelta: 1
        )

        #expect(throws: AnalysisCaseValidationError.invalidMapState) {
            try analysisCase.validateForPersistence()
        }
    }

    @Test("map content failures distinguish offline, network, and unavailable states")
    func classifiesMapImageryFailures() throws {
        let offline = AnalysisMapImageryAvailability.failure(
            for: URLError(.notConnectedToInternet),
            networkAvailable: false
        )
        #expect(offline == .offline)
        #expect(offline.title == "Map is offline")
        #expect(offline.message?.contains("saved map annotations remain available") == true)

        let networkFailure = AnalysisMapImageryAvailability.failure(
            for: URLError(.timedOut),
            networkAvailable: true
        )
        guard case .networkFailure = networkFailure else {
            Issue.record("Expected a connected request timeout to be a network failure")
            return
        }
        #expect(networkFailure.title == "Map network request failed")

        let imageryFailure = AnalysisMapImageryAvailability.failure(
            for: NSError(
                domain: "MapImageryTest",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "No tiles for this region"]
            ),
            networkAvailable: true
        )
        #expect(imageryFailure == .unavailable("No tiles for this region"))
        #expect(imageryFailure.title == "Map content unavailable")
        #expect(imageryFailure.message?.contains("different scale, style, or location") == true)
    }

    @Test("timestamp validation rejects invalid dates, offsets, and non-user case entries")
    func rejectsInvalidTimestampEvidence() async throws {
        let fixture = try AnalysisFixture(contents: "invalid timeline source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        var analysisCase = AnalysisCase.create(for: revision, appBuild: "test")
        let invalid = AnalysisTimestampEvidence(
            kind: .observation,
            value: AnalysisTimestampValue(
                year: 2026,
                month: 2,
                day: 30,
                precision: .day,
                utcOffsetMinutes: 15 * 60
            ),
            source: .userEntered,
            sourceDetail: "Test"
        )
        analysisCase.setTimestampEvidence(invalid)
        #expect(throws: AnalysisCaseValidationError.invalidTimestampEvidence) {
            try analysisCase.validateForPersistence()
        }

        var sourceDerived = AnalysisCase.create(for: revision, appBuild: "test")
        sourceDerived.timestampEvidence = [AnalysisTimestampEvidence(
            kind: .capture,
            value: AnalysisTimestampValue(
                year: 2026,
                month: 7,
                day: 30,
                precision: .day,
                utcOffsetMinutes: nil
            ),
            source: .embeddedMetadata,
            sourceDetail: "EXIF"
        )]
        #expect(throws: AnalysisCaseValidationError.invalidTimestampEvidence) {
            try sourceDerived.validateForPersistence()
        }
    }

    @Test("untimed observations require a title, note, and unique IDs")
    func rejectsInvalidObservations() async throws {
        let fixture = try AnalysisFixture(contents: "invalid observation source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        var analysisCase = AnalysisCase.create(for: revision, appBuild: "test")
        let invalid = AnalysisObservation(title: "Observation", note: "   ")
        analysisCase.observations = [invalid]
        #expect(throws: AnalysisCaseValidationError.invalidObservations) {
            try analysisCase.validateForPersistence()
        }

        let valid = AnalysisObservation(title: "Weather", note: "Overcast conditions")
        analysisCase.observations = [valid, valid]
        #expect(throws: AnalysisCaseValidationError.invalidObservations) {
            try analysisCase.validateForPersistence()
        }
    }

    @Test("ImageIO GPS leaf names and EXIF OffsetTimeOriginal resolve absolute times")
    func resolvesImageIOGPSAndCaptureOffset() {
        let raw = [
            AnalysisRawMetadataEntry(
                id: "gps.date", namespace: "GPS", key: "DateStamp",
                value: "2026:07:30", origin: .gps
            ),
            AnalysisRawMetadataEntry(
                id: "gps.time", namespace: "GPS", key: "TimeStamp",
                value: "17:42:10.00", origin: .gps
            ),
            AnalysisRawMetadataEntry(
                id: "exif.offset", namespace: "EXIF", key: "OffsetTimeOriginal",
                value: "+02:00", origin: .exif
            ),
        ]
        #expect(raw.gpsValue("DateStamp") == "2026:07:30")
        #expect(raw.gpsValue("TimeStamp") == "17:42:10.00")

        let capture = SourceFactsAnalyzer.captureDate("2026:07:30 19:42:10", rawMetadata: raw)
        #expect(capture == "2026:07:30 19:42:10+02:00")
        // An explicit offset already in the value wins; a malformed offset tag is ignored.
        #expect(SourceFactsAnalyzer.captureDate("2026:07:30 19:42:10Z", rawMetadata: raw)
            == "2026:07:30 19:42:10Z")
        let badOffset = [AnalysisRawMetadataEntry(
            id: "exif.offset", namespace: "EXIF", key: "OffsetTimeOriginal",
            value: "   :  ", origin: .exif
        )]
        #expect(SourceFactsAnalyzer.captureDate("2026:07:30 19:42:10", rawMetadata: badOffset)
            == "2026:07:30 19:42:10")

        let facts = makeSourceFacts(
            fileModificationDate: Date(timeIntervalSince1970: 1_700_000_000),
            captureDate: capture,
            captureTimezoneKnown: true
        )
        let derived = AnalysisTimelineResolver.sourceEvidence(from: facts, rawMetadata: raw)
        let gps = derived.first { $0.kind == .gps }
        #expect(gps?.value.timezoneKnown == true)
        let resolvedCapture = derived.first { $0.kind == .capture }
        #expect(resolvedCapture?.value.utcOffsetMinutes == 120)
        #expect(resolvedCapture?.value.resolvedInstant == gps?.value.resolvedInstant)
    }

    @Test("timeline keeps timezone-unknown capture evidence distinct and detects known conflicts")
    func resolvesTimestampEvidenceAndConflicts() {
        let facts = makeSourceFacts(
            fileModificationDate: Date(timeIntervalSince1970: 1_700_000_000),
            captureDate: "2026:07:30 19:42:10",
            captureTimezoneKnown: false
        )
        let derived = AnalysisTimelineResolver.sourceEvidence(from: facts)
        let capture = derived.first { $0.kind == .capture }
        #expect(capture?.value.formatted == "2026-07-30 19:42:10")
        #expect(capture?.value.timezoneKnown == false)
        #expect(capture?.value.resolvedInstant == nil)
        #expect(derived.first { $0.kind == .fileModification }?.value.timezoneKnown == true)

        let gps = AnalysisTimelineResolver.sourceEvidence(
            from: facts,
            rawMetadata: [
                AnalysisRawMetadataEntry(
                    id: "gps.date",
                    namespace: "GPS",
                    key: "GPSDateStamp",
                    value: "2026:07:30",
                    origin: .gps
                ),
                AnalysisRawMetadataEntry(
                    id: "gps.time",
                    namespace: "GPS",
                    key: "GPSTimeStamp",
                    value: "17:42:10",
                    origin: .gps
                ),
            ]
        ).first { $0.kind == .gps }
        #expect(gps?.value.formatted == "2026-07-30 17:42:10 UTC")
        #expect(gps?.value.timezoneKnown == true)

        let knownCapture = AnalysisTimestampEvidence(
            kind: .capture,
            value: AnalysisTimestampValue(
                year: 2026,
                month: 7,
                day: 30,
                hour: 20,
                minute: 0,
                second: 0,
                precision: .second,
                utcOffsetMinutes: 0
            ),
            source: .embeddedMetadata,
            sourceDetail: "EXIF"
        )
        let knownGPS = AnalysisTimestampEvidence(
            kind: .gps,
            value: AnalysisTimestampValue(
                year: 2026,
                month: 7,
                day: 30,
                hour: 19,
                minute: 0,
                second: 0,
                precision: .second,
                utcOffsetMinutes: 0
            ),
            source: .gpsMetadata,
            sourceDetail: "GPS"
        )
        let conflicts = AnalysisTimelineResolver.conflicts(in: [knownCapture, knownGPS])
        #expect(conflicts.count == 1)
        #expect(conflicts.first?.evidenceIDs == [knownCapture.id, knownGPS.id])
    }

    @Test("normalized photo annotations round-trip in the source-bound case")
    func annotationRoundTrip() async throws {
        let fixture = try AnalysisFixture(contents: "annotated source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        var analysisCase = AnalysisCase.create(
            for: revision,
            appBuild: "test",
            now: Date(timeIntervalSince1970: 10)
        )
        let annotation = AnalysisAnnotation(
            kind: .distance,
            geometry: .segment(
                start: AnalysisNormalizedPoint(x: 0.125, y: 0.25),
                end: AnalysisNormalizedPoint(x: 0.875, y: 0.75)
            ),
            style: AnalysisAnnotationStyle(
                color: .custom(AnalysisAnnotationCustomColor(
                    red: 0.1,
                    green: 0.4,
                    blue: 0.9,
                    opacity: 0.8
                )),
                lineWidthPoints: 3,
                fillOpacity: 0
            ),
            isVisible: false,
            findingIDs: ["metadata.orientation-conflict"],
            measurementCalibration: AnalysisMeasurementCalibration(
                knownLength: 42,
                unit: .centimeters
            ),
            now: Date(timeIntervalSince1970: 11)
        )
        analysisCase.setAnnotation(annotation, now: Date(timeIntervalSince1970: 12))

        try await repository.save(analysisCase)
        let match = await repository.loadMostRelevantCase(for: revision)

        guard case .exact(let reopened) = match else {
            Issue.record("Expected the annotated case to reopen")
            return
        }
        #expect(reopened.annotations.first?.id == annotation.id)
        #expect(reopened.annotations.first?.geometry == annotation.geometry)
        #expect(reopened.annotations.first?.isVisible == false)
        #expect(reopened.annotations.first?.findingIDs == ["metadata.orientation-conflict"])
        #expect(
            reopened.annotations.first?.measurementCalibration
                == annotation.measurementCalibration
        )
        #expect(reopened.annotations.first?.updatedAt == Date(timeIntervalSince1970: 12))
        #expect(reopened.updatedAt == Date(timeIntervalSince1970: 12))
        try reopened.validateForPersistence()
    }

    @Test("finding links are stable, unique, removable annotation references")
    func findingLinks() throws {
        var annotation = AnalysisAnnotation(
            kind: .rectangle,
            geometry: .bounds(AnalysisNormalizedBounds(
                minimum: AnalysisNormalizedPoint(x: 0.1, y: 0.2),
                maximum: AnalysisNormalizedPoint(x: 0.8, y: 0.9)
            ))
        )

        let inserted = annotation.setFindingLinked(
            "metadata.orientation-conflict",
            isLinked: true
        )
        let duplicate = annotation.setFindingLinked(
            "metadata.orientation-conflict",
            isLinked: true
        )
        #expect(inserted)
        #expect(!duplicate)
        #expect(annotation.findingIDs == ["metadata.orientation-conflict"])
        try annotation.validate()

        let invalid = annotation.setFindingLinked("   ", isLinked: true)
        let removed = annotation.setFindingLinked(
            "metadata.orientation-conflict",
            isLinked: false
        )
        let missing = annotation.setFindingLinked(
            "metadata.orientation-conflict",
            isLinked: false
        )
        #expect(!invalid)
        #expect(removed)
        #expect(!missing)
        #expect(annotation.findingIDs.isEmpty)
        try annotation.validate()
    }

    @Test("annotation validation rejects mismatched, out-of-range, and duplicate geometry")
    func rejectsInvalidAnnotations() async throws {
        let fixture = try AnalysisFixture(contents: "invalid annotation source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        var analysisCase = AnalysisCase.create(for: revision, appBuild: "test")
        let id = UUID()
        let invalid = AnalysisAnnotation(
            id: id,
            kind: .rectangle,
            geometry: .segment(
                start: AnalysisNormalizedPoint(x: -0.1, y: 0.2),
                end: AnalysisNormalizedPoint(x: 0.8, y: 0.9)
            )
        )
        analysisCase.setAnnotation(invalid)

        #expect(throws: AnalysisCaseValidationError.invalidAnnotations) {
            try analysisCase.validateForPersistence()
        }

        let valid = AnalysisAnnotation(
            id: id,
            kind: .label,
            geometry: .anchor(AnalysisNormalizedPoint(x: 0.5, y: 0.5)),
            text: "Subject"
        )
        analysisCase.setAnnotation(valid)
        analysisCase.annotations.append(valid)
        #expect(throws: AnalysisCaseValidationError.invalidAnnotations) {
            try analysisCase.validateForPersistence()
        }
    }

    @Test("every planned photo-markup kind has a valid normalized geometry")
    func supportsPlannedAnnotationKinds() throws {
        let start = AnalysisNormalizedPoint(x: 0.1, y: 0.2)
        let end = AnalysisNormalizedPoint(x: 0.8, y: 0.9)
        let bounds = AnalysisNormalizedBounds(minimum: start, maximum: end)
        let annotations = [
            AnalysisAnnotation(kind: .line, geometry: .segment(start: start, end: end)),
            AnalysisAnnotation(kind: .arrow, geometry: .segment(start: start, end: end)),
            AnalysisAnnotation(kind: .distance, geometry: .segment(start: start, end: end)),
            AnalysisAnnotation(kind: .rectangle, geometry: .bounds(bounds)),
            AnalysisAnnotation(kind: .ellipse, geometry: .bounds(bounds)),
            AnalysisAnnotation(kind: .polygon, geometry: .polygon([
                start,
                AnalysisNormalizedPoint(x: 0.8, y: 0.2),
                end,
            ])),
            AnalysisAnnotation(kind: .label, geometry: .anchor(start), text: "Detail"),
            AnalysisAnnotation(kind: .counter, geometry: .anchor(start), counterNumber: 1),
        ]

        #expect(annotations.map(\.kind) == AnalysisAnnotationKind.allCases)
        for annotation in annotations {
            try annotation.validate()
        }
    }

    @Test("annotation gesture geometry standardizes reverse drags and rejects collapsed shapes")
    func buildsAnnotationGestureGeometry() throws {
        let start = AnalysisNormalizedPoint(x: 0.8, y: 0.9)
        let end = AnalysisNormalizedPoint(x: 0.2, y: 0.3)

        let rectangle = try #require(
            AnalysisAnnotationGeometryBuilder.geometry(
                for: .rectangle,
                start: start,
                end: end
            )
        )
        #expect(rectangle == .bounds(AnalysisNormalizedBounds(
            minimum: AnalysisNormalizedPoint(x: 0.2, y: 0.3),
            maximum: AnalysisNormalizedPoint(x: 0.8, y: 0.9)
        )))
        #expect(AnalysisAnnotationGeometryBuilder.geometry(
            for: .line,
            start: start,
            end: start
        ) == nil)
        #expect(AnalysisAnnotationGeometryBuilder.geometry(
            for: .ellipse,
            start: start,
            end: start
        ) == nil)
    }

    @Test("select-tool geometry edits move, clamp, and resize annotations")
    func editsAnnotationGeometry() throws {
        let originalBounds = AnalysisAnnotationGeometry.bounds(AnalysisNormalizedBounds(
            minimum: AnalysisNormalizedPoint(x: 0.2, y: 0.3),
            maximum: AnalysisNormalizedPoint(x: 0.6, y: 0.8)
        ))
        let moved = AnalysisAnnotationGeometryEditor.moving(
            originalBounds,
            from: AnalysisNormalizedPoint(x: 0.3, y: 0.4),
            to: AnalysisNormalizedPoint(x: 0.9, y: 0.9)
        )
        guard case .bounds(let movedBounds) = moved else {
            Issue.record("Expected moved bounds geometry")
            return
        }
        #expect(abs(movedBounds.minimum.x - 0.6) < 1e-12)
        #expect(abs(movedBounds.minimum.y - 0.5) < 1e-12)
        #expect(movedBounds.maximum == AnalysisNormalizedPoint(x: 1, y: 1))

        let resizedBounds = AnalysisAnnotationGeometryEditor.resizing(
            originalBounds,
            controlPoint: .boundsMaximumXMinimumY,
            to: AnalysisNormalizedPoint(x: 0.9, y: 0.1)
        )
        #expect(resizedBounds == .bounds(AnalysisNormalizedBounds(
            minimum: AnalysisNormalizedPoint(x: 0.2, y: 0.1),
            maximum: AnalysisNormalizedPoint(x: 0.9, y: 0.8)
        )))

        let segment = AnalysisAnnotationGeometry.segment(
            start: AnalysisNormalizedPoint(x: 0.1, y: 0.2),
            end: AnalysisNormalizedPoint(x: 0.8, y: 0.9)
        )
        #expect(AnalysisAnnotationGeometryEditor.resizing(
            segment,
            controlPoint: .segmentStart,
            to: AnalysisNormalizedPoint(x: 0.3, y: 0.4)
        ) == .segment(
            start: AnalysisNormalizedPoint(x: 0.3, y: 0.4),
            end: AnalysisNormalizedPoint(x: 0.8, y: 0.9)
        ))
        #expect(AnalysisAnnotationGeometryEditor.resizing(
            segment,
            controlPoint: .segmentEnd,
            to: AnalysisNormalizedPoint(x: 0.1, y: 0.2)
        ) == nil)

        let polygonPoints = [
            AnalysisNormalizedPoint(x: 0.125, y: 0.125),
            AnalysisNormalizedPoint(x: 0.625, y: 0.125),
            AnalysisNormalizedPoint(x: 0.375, y: 0.625),
        ]
        let polygon = AnalysisAnnotationGeometry.polygon(polygonPoints)
        #expect(AnalysisAnnotationGeometryEditor.resizing(
            polygon,
            controlPoint: .polygonVertex(2),
            to: AnalysisNormalizedPoint(x: 0.5, y: 0.75)
        ) == .polygon([
            polygonPoints[0],
            polygonPoints[1],
            AnalysisNormalizedPoint(x: 0.5, y: 0.75),
        ]))
        #expect(AnalysisAnnotationGeometryEditor.moving(
            polygon,
            from: AnalysisNormalizedPoint(x: 0.375, y: 0.375),
            to: AnalysisNormalizedPoint(x: 0.5, y: 0.5)
        ) == .polygon([
            AnalysisNormalizedPoint(x: 0.25, y: 0.25),
            AnalysisNormalizedPoint(x: 0.75, y: 0.25),
            AnalysisNormalizedPoint(x: 0.5, y: 0.75),
        ]))

        let annotation = AnalysisAnnotation(kind: .line, geometry: segment)
        let transform = try DisplayImageTransform(
            sourcePixelWidth: 1_000,
            sourcePixelHeight: 1_000,
            exifOrientation: 1
        )
        let mapper = AnalysisAnnotationCoordinateMapper(
            annotationTransform: transform,
            displayTransform: transform
        )
        let viewGeometry = try ImageInspectionGeometry(
            imagePixelSize: CGSize(width: 1_000, height: 1_000),
            containerRect: CGRect(x: 0, y: 0, width: 1_000, height: 1_000)
        )
        #expect(AnalysisAnnotationHitTester.editTarget(
            at: CGPoint(x: 100, y: 200),
            selectedAnnotationID: annotation.id,
            annotations: [annotation],
            geometry: viewGeometry,
            coordinateMapper: mapper
        ) == .resize(annotationID: annotation.id, controlPoint: .segmentStart))
        #expect(AnalysisAnnotationHitTester.editTarget(
            at: CGPoint(x: 450, y: 550),
            selectedAnnotationID: annotation.id,
            annotations: [annotation],
            geometry: viewGeometry,
            coordinateMapper: mapper
        ) == .move(annotationID: annotation.id))
    }

    @Test("annotation coordinates survive developed crop and straighten round-trips")
    func annotationCoordinateRoundTrip() throws {
        let annotationTransform = try DisplayImageTransform(
            sourcePixelWidth: 6_000,
            sourcePixelHeight: 4_000,
            exifOrientation: 6
        )
        let displayTransform = try DisplayImageTransform(
            sourcePixelWidth: 6_000,
            sourcePixelHeight: 4_000,
            exifOrientation: 6,
            developedCrop: DisplayImageTransform.DevelopedCrop(
                sourceNormalizedRect: CGRect(x: 0.1, y: 0.15, width: 0.75, height: 0.7),
                straightenAngleDegrees: 4.5
            )
        )
        let mapper = AnalysisAnnotationCoordinateMapper(
            annotationTransform: annotationTransform,
            displayTransform: displayTransform
        )
        let original = AnalysisNormalizedPoint(x: 0.42, y: 0.61)

        let displayed = mapper.displayPoint(from: original)
        let roundTrip = mapper.annotationPoint(from: displayed)

        #expect(abs(roundTrip.x - original.x) < 1e-9)
        #expect(abs(roundTrip.y - original.y) < 1e-9)
        #expect(abs(Double(displayed.x) - original.x) > 0.01)
    }

    @Test("annotation coordinates survive every orientation and fitted view size")
    func annotationCoordinatesAcrossOrientationsAndViewSizes() throws {
        let annotationPoints = [
            AnalysisNormalizedPoint(x: 0.4, y: 0.4),
            AnalysisNormalizedPoint(x: 0.5, y: 0.5),
            AnalysisNormalizedPoint(x: 0.6, y: 0.6),
        ]
        let containers = [
            CGRect(x: 0, y: 0, width: 320, height: 900),
            CGRect(x: 17, y: 29, width: 1_200, height: 360),
            CGRect(x: 41, y: 73, width: 257, height: 257),
        ]

        for orientation in DisplayImageTransform.Orientation.allCases {
            let annotationTransform = try DisplayImageTransform(
                sourcePixelWidth: 6_000,
                sourcePixelHeight: 4_000,
                exifOrientation: orientation.rawValue
            )
            let displayTransform = try DisplayImageTransform(
                sourcePixelWidth: 6_000,
                sourcePixelHeight: 4_000,
                exifOrientation: orientation.rawValue,
                developedCrop: DisplayImageTransform.DevelopedCrop(
                    sourceNormalizedRect: CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6),
                    straightenAngleDegrees: 7.5
                )
            )
            let mapper = AnalysisAnnotationCoordinateMapper(
                annotationTransform: annotationTransform,
                displayTransform: displayTransform
            )

            for container in containers {
                let viewGeometry = try ImageInspectionGeometry(
                    imagePixelSize: displayTransform.displayedPixelSize,
                    containerRect: container
                )

                for annotationPoint in annotationPoints {
                    let displayPoint = mapper.displayPoint(from: annotationPoint)
                    let viewPoint = viewGeometry.viewPoint(fromNormalizedDisplay: displayPoint)
                    let recoveredDisplayPoint = try #require(
                        viewGeometry.normalizedDisplayPoint(fromViewPoint: viewPoint)
                    )
                    let recoveredAnnotationPoint = mapper.annotationPoint(
                        from: recoveredDisplayPoint
                    )

                    #expect(abs(recoveredAnnotationPoint.x - annotationPoint.x) < 1e-9)
                    #expect(abs(recoveredAnnotationPoint.y - annotationPoint.y) < 1e-9)
                }
            }
        }
    }

    @Test("distance annotations report original source pixels for every EXIF orientation")
    func sourcePixelDistanceAcrossOrientations() throws {
        for orientation in DisplayImageTransform.Orientation.allCases {
            let transform = try DisplayImageTransform(
                sourcePixelWidth: 4_000,
                sourcePixelHeight: 3_000,
                exifOrientation: orientation.rawValue
            )
            let sourceStart = CGPoint(x: 400, y: 600)
            let sourceEnd = CGPoint(x: 1_300, y: 1_800)
            let displayedStart = transform.displayNormalizedPoint(fromSourcePixel: sourceStart)
            let displayedEnd = transform.displayNormalizedPoint(fromSourcePixel: sourceEnd)
            let annotation = AnalysisAnnotation(
                kind: .distance,
                geometry: .segment(
                    start: AnalysisNormalizedPoint(
                        x: displayedStart.x,
                        y: displayedStart.y
                    ),
                    end: AnalysisNormalizedPoint(
                        x: displayedEnd.x,
                        y: displayedEnd.y
                    )
                )
            )
            let measurement = try #require(AnalysisSourcePixelMeasurement(
                annotation: annotation,
                annotationTransform: transform
            ))

            #expect(abs(measurement.start.x - sourceStart.x) < 1e-9)
            #expect(abs(measurement.start.y - sourceStart.y) < 1e-9)
            #expect(abs(measurement.end.x - sourceEnd.x) < 1e-9)
            #expect(abs(measurement.end.y - sourceEnd.y) < 1e-9)
            #expect(abs(measurement.length - 1_500) < 1e-9)
            let localizedLength = Double(1_500).formatted(
                .number.precision(.fractionLength(0)).grouping(.automatic)
            )
            #expect(measurement.formattedLength == localizedLength + " px")
        }
    }

    @Test("source-pixel measurement ignores developed crop and preview geometry")
    func sourcePixelDistanceIsRepresentationIndependent() throws {
        let annotationTransform = try DisplayImageTransform(
            sourcePixelWidth: 6_000,
            sourcePixelHeight: 4_000,
            exifOrientation: 6
        )
        let developedTransform = try DisplayImageTransform(
            sourcePixelWidth: 6_000,
            sourcePixelHeight: 4_000,
            exifOrientation: 6,
            developedCrop: DisplayImageTransform.DevelopedCrop(
                sourceNormalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.7, height: 0.6),
                straightenAngleDegrees: 5
            )
        )
        let mapper = AnalysisAnnotationCoordinateMapper(
            annotationTransform: annotationTransform,
            displayTransform: developedTransform
        )
        let annotation = AnalysisAnnotation(
            kind: .distance,
            geometry: .segment(
                start: AnalysisNormalizedPoint(x: 0.25, y: 0.25),
                end: AnalysisNormalizedPoint(x: 0.75, y: 0.25)
            )
        )
        let before = try #require(AnalysisSourcePixelMeasurement(
            annotation: annotation,
            annotationTransform: annotationTransform
        ))
        guard case .segment(let start, let end) = annotation.geometry else {
            Issue.record("Expected distance segment")
            return
        }
        let displayedStart = mapper.displayPoint(from: start)
        let displayedEnd = mapper.displayPoint(from: end)

        #expect(abs(before.length - 2_000) < 1e-9)
        #expect(hypot(
            displayedEnd.x - displayedStart.x,
            displayedEnd.y - displayedStart.y
        ) != before.length)
        #expect(AnalysisSourcePixelMeasurement(
            annotation: AnalysisAnnotation(kind: .line, geometry: annotation.geometry),
            annotationTransform: annotationTransform
        ) == nil)
    }

    @Test("arrow midpoint anchor bends the arrow through the dragged point, translates with move, and snaps straight")
    func arrowMidpointBendAndMove() throws {
        let arrow = AnalysisAnnotation(
            kind: .arrow,
            geometry: .segment(
                start: AnalysisNormalizedPoint(x: 0.2, y: 0.5),
                end: AnalysisNormalizedPoint(x: 0.8, y: 0.5)
            )
        )

        // Dragging the midpoint anchor sets curveMidpoint so the Bézier curve passes directly through it at t = 0.5.
        let bentTarget = AnalysisNormalizedPoint(x: 0.5, y: 0.2)
        let bent = try #require(AnalysisAnnotationGeometryEditor.resizingAnnotation(
            arrow,
            controlPoint: .arrowMidpoint,
            to: bentTarget
        ))
        #expect(bent.curveMidpoint == bentTarget)
        try bent.validate()

        let startPt = CGPoint(x: 20, y: 50)
        let midPt = CGPoint(x: 50, y: 20)
        let endPt = CGPoint(x: 80, y: 50)
        let control = AnalysisAnnotation.quadraticControlPoint(start: startPt, midpoint: midPt, end: endPt)
        let evaluatedMid = AnalysisAnnotation.quadraticPoint(start: startPt, control: control, end: endPt, t: 0.5)
        #expect(abs(evaluatedMid.x - midPt.x) < 1e-6)
        #expect(abs(evaluatedMid.y - midPt.y) < 1e-6)

        // Moving the bent arrow translates endpoints and curveMidpoint together.
        let moved = AnalysisAnnotationGeometryEditor.movingAnnotation(
            bent,
            from: AnalysisNormalizedPoint(x: 0.5, y: 0.5),
            to: AnalysisNormalizedPoint(x: 0.6, y: 0.6)
        )
        #expect(abs((moved.curveMidpoint?.x ?? 0) - 0.6) < 1e-9)
        #expect(abs((moved.curveMidpoint?.y ?? 0) - 0.3) < 1e-9)

        // Dragging the midpoint back onto the chord midpoint snaps curveMidpoint back to nil (straight).
        let straightened = try #require(AnalysisAnnotationGeometryEditor.resizingAnnotation(
            bent,
            controlPoint: .arrowMidpoint,
            to: AnalysisNormalizedPoint(x: 0.501, y: 0.501)
        ))
        #expect(straightened.curveMidpoint == nil)

        // Non-arrow annotations cannot carry a curveMidpoint.
        let invalidLine = AnalysisAnnotation(
            kind: .line,
            geometry: arrow.geometry,
            curveMidpoint: bentTarget
        )
        #expect(throws: AnalysisAnnotationValidationError.invalidGeometry) {
            try invalidLine.validate()
        }
    }

    @Test("moving a group of annotations translates them rigidly and clamps to canvas bounds")
    func movingAnnotationGroupClampsRigidly() throws {
        let first = AnalysisAnnotation(
            kind: .rectangle,
            geometry: .bounds(AnalysisNormalizedBounds(
                minimum: AnalysisNormalizedPoint(x: 0.1, y: 0.2),
                maximum: AnalysisNormalizedPoint(x: 0.3, y: 0.4)
            ))
        )
        let second = AnalysisAnnotation(
            kind: .arrow,
            geometry: .segment(
                start: AnalysisNormalizedPoint(x: 0.5, y: 0.5),
                end: AnalysisNormalizedPoint(x: 0.8, y: 0.6)
            ),
            curveMidpoint: AnalysisNormalizedPoint(x: 0.65, y: 0.45)
        )

        // Attempting to move right by +0.5 is clamped to +0.2 (the headroom of `second`'s x = 0.8),
        // so both annotations shift by exactly +0.2 and maintain their relative spacing.
        let moved = AnalysisAnnotationGeometryEditor.movingAnnotations(
            [first, second],
            from: AnalysisNormalizedPoint(x: 0.2, y: 0.3),
            to: AnalysisNormalizedPoint(x: 0.7, y: 0.4)
        )
        #expect(moved.count == 2)
        if case .bounds(let rect) = moved[0].geometry {
            #expect(abs(rect.minimum.x - 0.3) < 1e-9)
            #expect(abs(rect.maximum.x - 0.5) < 1e-9)
            #expect(abs(rect.minimum.y - 0.3) < 1e-9)
        } else {
            Issue.record("Expected moved rectangle bounds")
        }
        if case .segment(let start, let end) = moved[1].geometry {
            #expect(abs(start.x - 0.7) < 1e-9)
            #expect(abs(end.x - 1.0) < 1e-9)
            #expect(abs((moved[1].curveMidpoint?.x ?? 0) - 0.85) < 1e-9)
            #expect(abs((moved[1].curveMidpoint?.y ?? 0) - 0.55) < 1e-9)
        } else {
            Issue.record("Expected moved arrow segment")
        }
    }

    @Test("a calibrated segment converts every source-pixel distance across units")
    func calibratedDistanceConversion() throws {
        let transform = try DisplayImageTransform(
            sourcePixelWidth: 4_000,
            sourcePixelHeight: 3_000,
            exifOrientation: 6
        )
        let calibrationStart = transform.displayNormalizedPoint(
            fromSourcePixel: CGPoint(x: 100, y: 200)
        )
        let calibrationEnd = transform.displayNormalizedPoint(
            fromSourcePixel: CGPoint(x: 1_100, y: 200)
        )
        let calibration = AnalysisAnnotation(
            kind: .distance,
            geometry: .segment(
                start: AnalysisNormalizedPoint(
                    x: calibrationStart.x,
                    y: calibrationStart.y
                ),
                end: AnalysisNormalizedPoint(
                    x: calibrationEnd.x,
                    y: calibrationEnd.y
                )
            ),
            measurementCalibration: AnalysisMeasurementCalibration(
                knownLength: 25,
                unit: .centimeters
            )
        )
        let scale = try #require(AnalysisMeasurementScale(
            annotations: [calibration],
            annotationTransform: transform
        ))

        #expect(abs(scale.metersPerPixel - 0.00025) < 1e-12)
        #expect(abs(scale.length(forPixelLength: 500) - 12.5) < 1e-12)
        #expect(abs(
            scale.length(forPixelLength: 500, in: .inches) - 4.9212598425
        ) < 1e-9)
        #expect(scale.formattedLength(forPixelLength: 500).hasSuffix(" cm"))

        let measurement = try #require(AnalysisSourcePixelMeasurement(
            annotation: calibration,
            annotationTransform: transform
        ))
        #expect(measurement.formattedLength(calibratedBy: scale).contains("25 cm"))
        #expect(measurement.formattedLength(calibratedBy: scale).hasSuffix("px"))
    }

    @Test("calibration is valid only on one positive-length distance annotation")
    func validatesMeasurementCalibration() async throws {
        let invalidCalibration = AnalysisMeasurementCalibration(
            knownLength: 0,
            unit: .meters
        )
        let invalidKind = AnalysisAnnotation(
            kind: .line,
            geometry: .segment(
                start: AnalysisNormalizedPoint(x: 0.1, y: 0.1),
                end: AnalysisNormalizedPoint(x: 0.2, y: 0.2)
            ),
            measurementCalibration: AnalysisMeasurementCalibration(
                knownLength: 1,
                unit: .meters
            )
        )
        #expect(!invalidCalibration.isValid)
        #expect(throws: AnalysisAnnotationValidationError.invalidCalibration) {
            try invalidKind.validate()
        }

        let fixture = try AnalysisFixture(contents: "duplicate calibration source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        var analysisCase = AnalysisCase.create(for: revision, appBuild: "test")
        let segment = AnalysisAnnotationGeometry.segment(
            start: AnalysisNormalizedPoint(x: 0.1, y: 0.1),
            end: AnalysisNormalizedPoint(x: 0.8, y: 0.8)
        )
        analysisCase.setAnnotation(AnalysisAnnotation(
            kind: .distance,
            geometry: segment,
            measurementCalibration: AnalysisMeasurementCalibration(
                knownLength: 1,
                unit: .meters
            )
        ))
        analysisCase.setAnnotation(AnalysisAnnotation(
            kind: .distance,
            geometry: segment,
            measurementCalibration: AnalysisMeasurementCalibration(
                knownLength: 2,
                unit: .meters
            )
        ))

        #expect(throws: AnalysisCaseValidationError.invalidAnnotations) {
            try analysisCase.validateForPersistence()
        }
    }

    @Test("photo annotation history undoes, redoes, and discards a branched redo")
    func photoAnnotationUndoRedoTransactions() throws {
        let first = AnalysisAnnotation(
            kind: .label,
            geometry: .anchor(AnalysisNormalizedPoint(x: 0.2, y: 0.3)),
            text: "First"
        )
        let second = AnalysisAnnotation(
            kind: .label,
            geometry: .anchor(AnalysisNormalizedPoint(x: 0.7, y: 0.8)),
            text: "Second"
        )
        let replacement = AnalysisAnnotation(
            kind: .rectangle,
            geometry: .bounds(AnalysisNormalizedBounds(
                minimum: AnalysisNormalizedPoint(x: 0.1, y: 0.1),
                maximum: AnalysisNormalizedPoint(x: 0.4, y: 0.4)
            ))
        )
        var history = AnalysisAnnotationUndoHistory()

        history.record(before: [], after: [first], actionName: "Add Annotation")
        history.record(
            before: [first],
            after: [first, second],
            actionName: "Add Annotation"
        )

        #expect(history.undoActionName == "Add Annotation")
        #expect(history.undo() == [first])
        #expect(history.canRedo)
        #expect(history.redo() == [first, second])
        #expect(history.undo() == [first])

        history.record(
            before: [first],
            after: [first, replacement],
            actionName: "Add Annotation"
        )
        #expect(!history.canRedo)
        #expect(history.redo() == nil)
        #expect(history.undo() == [first])
        #expect(history.undo() == [])
        #expect(!history.canUndo)
    }

    @Test("photo annotation transfer creates independent source-safe copies")
    func photoAnnotationTransferCopies() throws {
        let timestamp = Date(timeIntervalSince1970: 100)
        let source = AnalysisAnnotation(
            kind: .distance,
            geometry: .segment(
                start: AnalysisNormalizedPoint(x: 0.1, y: 0.2),
                end: AnalysisNormalizedPoint(x: 0.8, y: 0.9)
            ),
            text: "Measured edge",
            note: "Keep this note",
            style: AnalysisAnnotationStyle(
                color: .palette(.cyan),
                lineWidthPoints: 4,
                fillOpacity: 0.2
            ),
            isVisible: false,
            findingIDs: ["source-only-finding"],
            measurementCalibration: AnalysisMeasurementCalibration(
                knownLength: 25,
                unit: .centimeters
            ),
            now: Date(timeIntervalSince1970: 50)
        )

        let copy = try #require(AnalysisAnnotationTransfer.copies(
            of: [source],
            now: timestamp
        ).first)

        #expect(copy.id != source.id)
        #expect(copy.kind == source.kind)
        #expect(copy.geometry == source.geometry)
        #expect(copy.text == source.text)
        #expect(copy.note == source.note)
        #expect(copy.style == source.style)
        #expect(copy.isVisible == source.isVisible)
        #expect(copy.findingIDs.isEmpty)
        #expect(copy.measurementCalibration == nil)
        #expect(copy.createdAt == timestamp)
        #expect(copy.updatedAt == timestamp)
        try copy.validate()
    }

    @Test("transferring a curved arrow preserves curveMidpoint")
    func transferPreservesCurveMidpoint() throws {
        let midpoint = AnalysisNormalizedPoint(x: 0.42, y: 0.28)
        let arrow = AnalysisAnnotation(
            kind: .arrow,
            geometry: .segment(
                start: AnalysisNormalizedPoint(x: 0.1, y: 0.5),
                end: AnalysisNormalizedPoint(x: 0.8, y: 0.5)
            ),
            curveMidpoint: midpoint,
            text: "Curved pointer"
        )

        let copy = try #require(AnalysisAnnotationTransfer.copies(of: [arrow]).first)

        #expect(copy.id != arrow.id)
        #expect(copy.kind == .arrow)
        #expect(copy.curveMidpoint == midpoint)
        try copy.validate()
    }

    @Test("comparison annotations stay synced with primary edits and refuse writes on sourceChanged")
    @MainActor
    func comparisonAnnotationsSyncAndGuardSourceChanged() async throws {
        let fixture = try AnalysisFixture(contents: "comparison primary")
        defer { fixture.remove() }
        let secondURL = fixture.directoryURL.appendingPathComponent("comparison-second.jpg")
        try Data("comparison second v1".utf8).write(to: secondURL)
        let primaryImage = ImageFile(url: fixture.fileURL)
        let secondImage = ImageFile(url: secondURL)

        let model = AnalysisWorkspaceModel(analyzers: [])
        model.open(primaryImage)
        try await waitForAnalysisState { model.loadState == .ready }

        // Seed comparison annotations on second image with two rapid edits.
        await model.loadComparisonAnnotations(for: secondImage)
        let firstComp = AnalysisAnnotation(
            kind: .label,
            geometry: .anchor(AnalysisNormalizedPoint(x: 0.2, y: 0.2)),
            text: "First"
        )
        let secondComp = AnalysisAnnotation(
            kind: .label,
            geometry: .anchor(AnalysisNormalizedPoint(x: 0.6, y: 0.6)),
            text: "Second"
        )
        model.setComparisonAnnotation(firstComp, for: secondImage)
        model.setComparisonAnnotation(secondComp, for: secondImage)
        #expect(model.photoAnnotations(for: secondImage).map(\.id) == [firstComp.id, secondComp.id])
        await model.flushPendingSaves()
        #expect(model.photoAnnotations(for: secondImage).map(\.id) == [firstComp.id, secondComp.id])

        // Primary live edits & undo remain authoritative even if primary was loaded into comparison cache.
        await model.loadComparisonAnnotations(for: primaryImage)
        let primaryLabel = AnalysisAnnotation(
            kind: .label,
            geometry: .anchor(AnalysisNormalizedPoint(x: 0.5, y: 0.5)),
            text: "Primary label"
        )
        model.setAnnotation(primaryLabel)
        #expect(model.photoAnnotations(for: primaryImage).map(\.id) == [primaryLabel.id])
        model.undoPhotoAnnotation()
        #expect(model.photoAnnotations(for: primaryImage).isEmpty)
        model.redoPhotoAnnotation()
        #expect(model.photoAnnotations(for: primaryImage).map(\.id) == [primaryLabel.id])
        await model.flushPendingSaves()

        // Mutate the second image's bytes on disk so its existing case becomes .sourceChanged.
        try Data("comparison second v2 changed bytes".utf8).write(to: secondURL)
        let blocked = AnalysisAnnotation(
            kind: .label,
            geometry: .anchor(AnalysisNormalizedPoint(x: 0.8, y: 0.8)),
            text: "Should be refused"
        )
        model.setComparisonAnnotation(blocked, for: secondImage)
        await model.flushPendingSaves()
        #expect(model.photoAnnotations(for: secondImage).map(\.id) == [firstComp.id, secondComp.id])
    }

    @Test("pasting photo annotations appends independent copies without changing map context")
    func pastesAnnotationsIntoTargetCase() async throws {
        let fixture = try AnalysisFixture(contents: "annotation paste target")
        defer { fixture.remove() }
        let image = ImageFile(url: fixture.fileURL)
        let revision = try await SourceImageRevision.capture(at: image.url)
        let existing = AnalysisAnnotation(
            kind: .label,
            geometry: .anchor(AnalysisNormalizedPoint(x: 0.2, y: 0.3)),
            text: "Existing"
        )
        var targetCase = AnalysisCase.create(for: revision, appBuild: "test")
        targetCase.setAnnotation(existing)
        let existingPhotoMapMarker = AnalysisMapAnnotation(
            kind: .marker,
            geometry: .point(AnalysisGeoCoordinate(latitude: 59.91, longitude: 10.75)),
            text: "Existing map context"
        )
        targetCase.setMapAnnotation(existingPhotoMapMarker)
        let repository = try await AnalysisCaseRepository.open(sourceFolderURL: fixture.directoryURL)
        try await repository.save(targetCase)

        let source = AnalysisAnnotation(
            kind: .rectangle,
            geometry: .bounds(AnalysisNormalizedBounds(
                minimum: AnalysisNormalizedPoint(x: 0.1, y: 0.2),
                maximum: AnalysisNormalizedPoint(x: 0.7, y: 0.8)
            )),
            note: "Copied note",
            findingIDs: ["source-finding"]
        )
        let model = AnalysisWorkspaceModel(analyzers: [])

        try await model.pastePhotoAnnotations([source], to: image)

        let match = await repository.loadMostRelevantCase(for: revision)
        guard case .exact(let pastedCase) = match else {
            Issue.record("Expected the target case after annotation paste")
            return
        }
        #expect(pastedCase.annotations.count == 2)
        #expect(pastedCase.annotations.first?.id == existing.id)
        let pasted = try #require(pastedCase.annotations.last)
        #expect(pasted.id != source.id)
        #expect(pasted.geometry == source.geometry)
        #expect(pasted.note == source.note)
        #expect(pasted.findingIDs.isEmpty)
        #expect(pastedCase.mapState.annotations.map(\.id) == [existingPhotoMapMarker.id])
        try pastedCase.validateForPersistence()
    }

    @Test("photo annotation history keeps only its configured transaction bound")
    func photoAnnotationUndoBound() {
        let annotation = AnalysisAnnotation(
            kind: .label,
            geometry: .anchor(AnalysisNormalizedPoint(x: 0.5, y: 0.5)),
            text: "Bound"
        )
        var history = AnalysisAnnotationUndoHistory(maximumTransactionCount: 2)

        history.record(before: [], after: [annotation], actionName: "One")
        history.record(before: [annotation], after: [], actionName: "Two")
        history.record(before: [], after: [annotation], actionName: "Three")

        #expect(history.undoActionName == "Three")
        #expect(history.undo() == [])
        #expect(history.undo() == [annotation])
        #expect(history.undo() == nil)
    }

    @Test("calibration replacement participates in photo annotation undo and redo")
    func calibrationUndoRedoTransaction() throws {
        let geometry = AnalysisAnnotationGeometry.segment(
            start: AnalysisNormalizedPoint(x: 0.1, y: 0.2),
            end: AnalysisNormalizedPoint(x: 0.8, y: 0.9)
        )
        let first = AnalysisAnnotation(
            kind: .distance,
            geometry: geometry,
            measurementCalibration: AnalysisMeasurementCalibration(
                knownLength: 20,
                unit: .centimeters
            )
        )
        let uncalibratedSecond = AnalysisAnnotation(kind: .distance, geometry: geometry)
        var second = uncalibratedSecond
        var clearedFirst = first
        clearedFirst.measurementCalibration = nil
        second.measurementCalibration = AnalysisMeasurementCalibration(
            knownLength: 8,
            unit: .inches
        )
        var history = AnalysisAnnotationUndoHistory()

        history.record(
            before: [first, uncalibratedSecond],
            after: [clearedFirst, second],
            actionName: "Set Measurement Calibration"
        )

        let undoResult = history.undo()
        let restored = try #require(undoResult)
        #expect(restored.first?.measurementCalibration?.knownLength == 20)
        #expect(restored.last?.measurementCalibration == nil)
        let redoResult = history.redo()
        let replaced = try #require(redoResult)
        #expect(replaced.first?.measurementCalibration == nil)
        #expect(replaced.last?.measurementCalibration?.unit == .inches)
    }

    @Test("consecutive style edits of one annotation fold into one undo step")
    func styleEditsCoalesce() throws {
        let base = AnalysisAnnotation(
            kind: .line,
            geometry: .segment(
                start: AnalysisNormalizedPoint(x: 0.1, y: 0.2),
                end: AnalysisNormalizedPoint(x: 0.8, y: 0.9)
            )
        )
        func styled(_ width: Double) -> AnalysisAnnotation {
            var copy = base
            copy.style.lineWidthPoints = width
            return copy
        }
        let key = "style.\(base.id.uuidString)"
        let start = Date(timeIntervalSince1970: 100)
        var history = AnalysisAnnotationUndoHistory()
        history.record(before: [base], after: [styled(3)], actionName: "Style", coalescingKey: key, now: start)
        history.record(before: [styled(3)], after: [styled(4)], actionName: "Style", coalescingKey: key,
                       now: start.addingTimeInterval(0.5))
        history.record(before: [styled(4)], after: [styled(5)], actionName: "Style", coalescingKey: key,
                       now: start.addingTimeInterval(1))
        #expect(history.undoTransactions.count == 1)
        // A pause longer than the interval starts a new step.
        history.record(before: [styled(5)], after: [styled(6)], actionName: "Style", coalescingKey: key,
                       now: start.addingTimeInterval(10))
        #expect(history.undoTransactions.count == 2)
        // An edit without the key never merges.
        history.record(before: [styled(6)], after: [styled(7)], actionName: "Edit",
                       now: start.addingTimeInterval(10.5))
        #expect(history.undoTransactions.count == 3)

        // A redone step doesn't absorb the next style edit.
        _ = history.undo()
        _ = history.redo()
        history.record(before: [styled(7)], after: [styled(8)], actionName: "Style", coalescingKey: key,
                       now: start.addingTimeInterval(10.6))
        #expect(history.undoTransactions.count == 4)
        // Dragging back to the starting value leaves no empty step.
        history.record(before: [styled(8)], after: [styled(7)], actionName: "Style", coalescingKey: key,
                       now: start.addingTimeInterval(10.7))
        #expect(history.undoTransactions.count == 3)

        _ = history.undo()
        let secondUndo = history.undo()
        #expect(try #require(secondUndo) == [styled(5)])
        let thirdUndo = history.undo()
        #expect(try #require(thirdUndo) == [base])
    }

    @Test("restoring an annotation transaction keeps the case persistently valid")
    func restoredAnnotationCollectionIsValid() async throws {
        let fixture = try AnalysisFixture(contents: "undo source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        var analysisCase = AnalysisCase.create(
            for: revision,
            appBuild: "test",
            now: Date(timeIntervalSince1970: 10)
        )
        let annotation = AnalysisAnnotation(
            kind: .line,
            geometry: .segment(
                start: AnalysisNormalizedPoint(x: 0.1, y: 0.2),
                end: AnalysisNormalizedPoint(x: 0.8, y: 0.9)
            ),
            now: Date(timeIntervalSince1970: 20)
        )

        analysisCase.replaceAnnotations([annotation], now: Date(timeIntervalSince1970: 15))

        #expect(analysisCase.annotations == [annotation])
        #expect(analysisCase.updatedAt == Date(timeIntervalSince1970: 20))
        try analysisCase.validateForPersistence()
    }

    @Test("cache keys include source, analyzer version, and sorted parameters")
    func cacheKeysAreExactAndDeterministic() {
        let first = AnalysisCacheKey(
            sourceSHA256: String(repeating: "a", count: 64),
            analyzerID: "metadata",
            analyzerVersion: 2,
            parameters: ["z": "last", "a": "first"]
        )
        let reordered = AnalysisCacheKey(
            sourceSHA256: String(repeating: "a", count: 64),
            analyzerID: "metadata",
            analyzerVersion: 2,
            parameters: ["a": "first", "z": "last"]
        )
        let newer = AnalysisCacheKey(
            sourceSHA256: String(repeating: "a", count: 64),
            analyzerID: "metadata",
            analyzerVersion: 3,
            parameters: ["a": "first", "z": "last"]
        )

        #expect(first == reordered)
        #expect(first != newer)
    }

    @Test("C2PA validity and signer trust remain separate")
    func c2paAxesRemainSeparate() {
        let untrusted = AnalysisC2PAEvidence(
            isPresent: true,
            result: C2PAValidationResult(
                status: .untrusted,
                message: "Signature valid; signer not trusted."
            )
        )
        #expect(untrusted.validity == .valid)
        #expect(untrusted.trust == .untrusted)

        let invalid = AnalysisC2PAEvidence(
            isPresent: true,
            result: C2PAValidationResult(
                status: .invalid,
                message: "Signature invalid."
            )
        )
        #expect(invalid.validity == .invalid)
        #expect(invalid.trust == .notApplicable)
    }

    @Test("metadata rules preserve and surface namespace conflicts")
    func metadataNamespaceConflict() {
        let facts = makeSourceFacts(camera: "Example Camera")
        let entries = [
            AnalysisRawMetadataEntry(
                id: "exif.orientation",
                namespace: "EXIF",
                key: "Orientation",
                value: "1",
                origin: .exif
            ),
            AnalysisRawMetadataEntry(
                id: "tiff.orientation",
                namespace: "TIFF",
                key: "Orientation",
                value: "6",
                origin: .tiff
            ),
        ]

        let findings = MetadataConsistencyRuleEngine.evaluate(
            facts: facts,
            rawMetadata: entries,
            analyzerID: "test",
            analyzerVersion: 1,
            now: Date(timeIntervalSince1970: 1)
        )

        let conflict = findings.first { $0.id == "metadata.namespace-conflict.orientation" }
        #expect(conflict?.severity == .caution)
        #expect(conflict?.technicalDetail.contains("EXIF.Orientation = 1") == true)
        #expect(conflict?.technicalDetail.contains("TIFF.Orientation = 6") == true)
        #expect(conflict?.includeInReport == true)
    }

    @Test("source-facts analysis does not modify source bytes or create sidecars")
    func sourceFactsAnalyzerIsReadOnly() async throws {
        let png = try #require(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        ))
        let fixture = try AnalysisFixture(data: png, extension: "png")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let beforeBytes = try Data(contentsOf: fixture.fileURL)
        let beforeContents = try Set(FileManager.default.contentsOfDirectory(
            atPath: fixture.directoryURL.path
        ))

        _ = try await SourceFactsAnalyzer().analyze(
            context: AnalysisAnalyzerContext(
                sourceURL: fixture.fileURL,
                sourceRevision: revision
            ),
            parameters: [:],
            progress: { _ in }
        )

        #expect(try Data(contentsOf: fixture.fileURL) == beforeBytes)
        #expect(try Set(FileManager.default.contentsOfDirectory(
            atPath: fixture.directoryURL.path
        )) == beforeContents)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.fileURL.deletingPathExtension().appendingPathExtension("xmp").path
        ))
    }

    @Test("runner publishes progress and cancellation as state")
    func runnerCancellation() async throws {
        let fixture = try AnalysisFixture(contents: "runner source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let runner = AnalysisRunner()
        let analyzer = SuspendedAnalysisAnalyzer()

        runner.start(
            analyzer,
            context: AnalysisAnalyzerContext(
                sourceURL: fixture.fileURL,
                sourceRevision: revision
            )
        )
        try await waitForAnalysisState {
            runner.runs.first?.status == .running
                && runner.runs.first?.progress == 0.5
        }
        runner.cancel(analyzerID: analyzer.identifier)
        try await waitForAnalysisState {
            runner.runs.first?.status == .cancelled
        }

        #expect(runner.runs.first?.completedAt != nil)
        #expect(runner.runs.first?.output == nil)
    }

    @Test("runner reuses only an exact completed cache key")
    func runnerCacheReuse() async throws {
        let fixture = try AnalysisFixture(contents: "cached source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let counter = AnalysisInvocationCounter()
        let analyzer = ImmediateAnalysisAnalyzer(counter: counter)
        let runner = AnalysisRunner()
        let context = AnalysisAnalyzerContext(
            sourceURL: fixture.fileURL,
            sourceRevision: revision
        )

        runner.start(analyzer, context: context, parameters: ["mode": "fast"])
        try await waitForAnalysisState {
            runner.runs.first?.status == .completed
        }
        runner.start(analyzer, context: context, parameters: ["mode": "fast"])
        await Task.yield()
        #expect(counter.count == 1)

        runner.start(analyzer, context: context, parameters: ["mode": "thorough"])
        try await waitForAnalysisState {
            runner.runs.first?.status == .completed && counter.count == 2
        }
        #expect(counter.count == 2)
    }

    @Test("superseded analyzer cannot replace or cancel the current run")
    func runnerSupersededRunIsolation() async throws {
        let fixture = try AnalysisFixture(contents: "overlapping source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let context = AnalysisAnalyzerContext(sourceURL: fixture.fileURL, sourceRevision: revision)
        let gate = AnalysisRunGate()
        let analyzer = GatedAnalysisAnalyzer(gate: gate)
        let runner = AnalysisRunner()

        runner.start(analyzer, context: context, parameters: ["run": "first"])
        try await waitForAnalysisState { gate.hasWaitingRun("first") }
        runner.start(analyzer, context: context, parameters: ["run": "second"])
        try await waitForAnalysisState { gate.hasWaitingRun("second") }

        // The first analyzer ignores cancellation until explicitly released. Its cancelled
        // completion must not publish over the second run or discard its cancellation handle.
        gate.release("first")
        try await waitForAnalysisState { gate.didFinishRun("first") }
        #expect(runner.runs.first?.status == .running)
        #expect(runner.runs.first?.progress == 0.5)

        runner.cancel(analyzerID: analyzer.identifier)
        gate.release("second")
        try await waitForAnalysisState { runner.runs.first?.status == .cancelled }
    }
}

private func makeSourceFacts(
    camera: String? = nil,
    fileModificationDate: Date? = nil,
    captureDate: String? = "2026:01:01 10:00:00",
    captureTimezoneKnown: Bool = false
) -> AnalysisSourceFacts {
    AnalysisSourceFacts(
        filename: "source.jpg",
        canonicalPath: "/tmp/source.jpg",
        sha256: String(repeating: "a", count: 64),
        byteCount: 10,
        fileExtension: "jpg",
        detectedTypeIdentifier: "public.jpeg",
        detectedMIMEType: "image/jpeg",
        pixelWidth: 10,
        pixelHeight: 10,
        orientation: 1,
        bitDepth: 8,
        hasAlpha: false,
        colorProfile: "sRGB",
        frameCount: 1,
        isAnimated: false,
        isHDR: false,
        fileCreationDate: nil,
        fileModificationDate: fileModificationDate,
        captureDate: captureDate,
        captureTimezoneKnown: captureTimezoneKnown,
        camera: camera,
        lens: nil,
        focalLength: nil,
        aperture: nil,
        shutterSpeed: nil,
        iso: nil,
        serialNumber: nil,
        software: nil,
        latitude: nil,
        longitude: nil,
        gpsTimestamp: nil,
        digitalSourceType: nil,
        sidecarPath: nil,
        sidecarModificationDate: nil,
        c2pa: AnalysisC2PAEvidence(
            isPresent: false,
            result: C2PAValidationResult(
                status: .notPresent,
                message: "No manifest."
            )
        )
    )
}

private struct AnalysisFixture {
    let directoryURL: URL
    let fileURL: URL

    init(contents: String, extension fileExtension: String = "jpg") throws {
        try self.init(data: Data(contents.utf8), extension: fileExtension)
    }

    init(data: Data, extension fileExtension: String) throws {
        directoryURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "apa-analysis-case-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: false
        )
        fileURL = directoryURL.appendingPathComponent("source.\(fileExtension)")
        try data.write(to: fileURL)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directoryURL)
    }
}

@MainActor
private final class AnalysisOpenedRepositories {
    var repositories: [AnalysisCaseRepository] = []
}

private final class AnalysisInvocationCounter {
    var count = 0
}

private struct ImmediateAnalysisAnalyzer: AnalysisAnalyzer {
    let identifier = "test-immediate"
    let version = 1
    let displayName = "Immediate test analyzer"
    let cost = AnalysisAnalyzerCost.fast
    let sourceRepresentation = AnalysisInputRepresentation.originalBytes
    let counter: AnalysisInvocationCounter

    func analyze(
        context: AnalysisAnalyzerContext,
        parameters: [String: String],
        progress: @MainActor @Sendable (Double) -> Void
    ) async throws -> AnalysisAnalyzerOutput {
        counter.count += 1
        progress(1)
        return AnalysisAnalyzerOutput()
    }
}

private struct SuspendedAnalysisAnalyzer: AnalysisAnalyzer {
    let identifier = "test-suspended"
    let version = 1
    let displayName = "Suspended test analyzer"
    let cost = AnalysisAnalyzerCost.fast
    let sourceRepresentation = AnalysisInputRepresentation.originalBytes

    func analyze(
        context: AnalysisAnalyzerContext,
        parameters: [String: String],
        progress: @MainActor @Sendable (Double) -> Void
    ) async throws -> AnalysisAnalyzerOutput {
        progress(0.5)
        try await Task.sleep(for: .seconds(30))
        return AnalysisAnalyzerOutput()
    }
}

@MainActor
private final class AnalysisRunGate {
    private var continuations: [String: CheckedContinuation<Void, Never>] = [:]
    private var finished: Set<String> = []

    func wait(_ name: String) async {
        await withCheckedContinuation { continuation in
            continuations[name] = continuation
        }
        finished.insert(name)
    }

    func hasWaitingRun(_ name: String) -> Bool { continuations[name] != nil }
    func didFinishRun(_ name: String) -> Bool { finished.contains(name) }

    func release(_ name: String) {
        continuations.removeValue(forKey: name)?.resume()
    }
}

private struct GatedAnalysisAnalyzer: AnalysisAnalyzer {
    let identifier = "test-gated"
    let version = 1
    let displayName = "Gated test analyzer"
    let cost = AnalysisAnalyzerCost.fast
    let sourceRepresentation = AnalysisInputRepresentation.originalBytes
    let gate: AnalysisRunGate

    func analyze(
        context: AnalysisAnalyzerContext,
        parameters: [String: String],
        progress: @MainActor @Sendable (Double) -> Void
    ) async throws -> AnalysisAnalyzerOutput {
        progress(0.5)
        await gate.wait(parameters["run"] ?? "unknown")
        return AnalysisAnalyzerOutput()
    }
}

private enum AnalysisTestTimeout: Error {
    case timedOut
}

/// Replaces the folder-local cases directory with a plain file so the next case save fails
/// with an error that does not trigger the Application Support fallback. Viewing a photo no
/// longer creates a case, so the directory may not exist yet.
private func blockAnalysisCasesDirectory(_ casesDirectory: URL) throws {
    try? FileManager.default.removeItem(at: casesDirectory)
    try FileManager.default.createDirectory(
        at: casesDirectory.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try Data("blocker".utf8).write(to: casesDirectory)
}

private func waitForAnalysisState(
    _ condition: @MainActor () -> Bool
) async throws {
    for _ in 0..<200 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw AnalysisTestTimeout.timedOut
}

private func waitForPersistedSolarOverlay(
    _ expected: AnalysisSolarOverlayState?,
    repository: AnalysisCaseRepository,
    revision: SourceImageRevision
) async throws {
    for _ in 0..<200 {
        if case .exact(let analysisCase) = await repository.loadMostRelevantCase(for: revision),
           analysisCase.mapState.solarOverlay == expected {
            return
        }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw AnalysisTestTimeout.timedOut
}

private func makeSolarOverlay(
    linkedTimestampEvidenceID: UUID? = nil
) -> AnalysisSolarOverlayState {
    AnalysisSolarOverlayState(
        timestamp: AnalysisTimestampValue(
            year: 2026,
            month: 8,
            day: 19,
            hour: 14,
            minute: 35,
            precision: .minute,
            utcOffsetMinutes: 120
        ),
        linkedTimestampEvidenceID: linkedTimestampEvidenceID,
        showsSunriseDirection: false,
        calculationMethod: .meeusNOAAV1
    )
}

@Suite("Analysis repository Dispatch executor")
struct AnalysisCaseRepositoryExecutorTests {
    @Test("repository construction resolves roots and prepares fallback storage on its retained worker")
    @MainActor
    func constructionTaskContext() async throws {
        let fixture = try AnalysisFixture(contents: "analysis construction source")
        defer { fixture.remove() }
        let queue = DispatchSerialQueue(label: "test.analysis-repository.construction")
        let canonicalRoot = fixture.directoryURL.standardizedFileURL.resolvingSymlinksInPath()
        let support = fixture.directoryURL.appendingPathComponent("prepared-support", isDirectory: true)
        let fileIO = AnalysisCaseRepositoryFileIO(
            canonicalSourceFolder: { url in
                #expect(queue.isIsolatingCurrentContext() == true)
                #expect(!Thread.isMainThread)
                #expect(AnalysisRepositoryExecutorContext.marker == "analysis-construction")
                #expect(url == fixture.directoryURL)
                return canonicalRoot
            },
            defaultApplicationSupportURL: {
                #expect(queue.isIsolatingCurrentContext() == true)
                #expect(!Thread.isMainThread)
                #expect(AnalysisRepositoryExecutorContext.marker == "analysis-construction")
                try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
                return support
            }
        )
        let repository = try await AnalysisRepositoryExecutorContext.$marker.withValue("analysis-construction") {
            try await AnalysisCaseRepository.open(
                sourceFolderURL: fixture.directoryURL,
                sourceFolderIsWritable: false,
                fileIO: fileIO,
                filesystemQueue: queue
            )
        }
        #expect(repository.filesystemQueue === queue)
        #expect(FileManager.default.fileExists(atPath: support.path))
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let analysisCase = AnalysisCase.create(for: revision)
        #expect(try await repository.save(analysisCase) == .applicationSupport)
        guard case .exact(let persisted) = await repository.loadMostRelevantCase(for: revision) else {
            Issue.record("Expected the saved case in the prepared fallback store")
            return
        }
        #expect(persisted.id == analysisCase.id)
        #expect(persisted.source.sha256 == revision.sha256)
        #expect(FileManager.default.fileExists(atPath: support
            .appendingPathComponent("AnalysisCases/cases")
            .appendingPathComponent("\(analysisCase.id.uuidString.lowercased()).analysis.json").path))
    }

    @Test("an explicit fallback root skips default Application Support preparation")
    func explicitSupportSkipsDefaultPreparation() async throws {
        let fixture = try AnalysisFixture(contents: "explicit support source")
        defer { fixture.remove() }
        _ = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: fixture.directoryURL.appendingPathComponent("support"),
            fileIO: AnalysisCaseRepositoryFileIO(defaultApplicationSupportURL: {
                Issue.record("Explicit support must not prepare the default directory")
                return fixture.directoryURL
            })
        )
    }

    @Test("pre-cancelled construction performs no provider access")
    func constructionPreCancellation() async {
        let root = URL(fileURLWithPath: "/virtual/analysis-root")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AnalysisCaseRepository.open(
                sourceFolderURL: root,
                fileIO: AnalysisCaseRepositoryFileIO(
                    canonicalSourceFolder: { url in
                        Issue.record("Cancelled construction must not resolve its source")
                        return url
                    },
                    defaultApplicationSupportURL: {
                        Issue.record("Cancelled construction must not prepare fallback storage")
                        return root
                    }
                )
            )
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test("cancellation during root preparation does not publish a repository", arguments: [false, true])
    func constructionCancellationDuringProviderAccess(cancelDuringSupport: Bool) async {
        let root = URL(fileURLWithPath: "/virtual/analysis-root")
        let task = Task {
            try await AnalysisCaseRepository.open(
                sourceFolderURL: root,
                fileIO: AnalysisCaseRepositoryFileIO(
                    canonicalSourceFolder: { url in
                        if !cancelDuringSupport { withUnsafeCurrentTask { $0?.cancel() } }
                        return url
                    },
                    defaultApplicationSupportURL: {
                        #expect(cancelDuringSupport, "Cancellation after canonicalization must skip fallback preparation")
                        withUnsafeCurrentTask { $0?.cancel() }
                        return root
                    }
                )
            )
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test("fallback transactions preserve cases and folder maps when a shared index alias is retargeted")
    @MainActor
    func sharedFallbackIndexTransactions() async throws {
        let fixture = try AnalysisFixture(contents: "shared fallback index")
        defer { fixture.remove() }
        let support = fixture.directoryURL.appendingPathComponent("support", isDirectory: true)
        let supportAlias = fixture.directoryURL.appendingPathComponent("support-alias", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: supportAlias, withDestinationURL: support)
        let gate = AnalysisRepositoryConstructionGate()
        defer { Task { await gate.open() } }
        let admission = AnalysisCaseFallbackWriteAdmission.shared
        let queue = DispatchSerialQueue(label: "test.analysis-repository.fallback-transaction")
        let firstRepository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: support,
            sourceFolderIsWritable: false,
            filesystemQueue: queue,
            didLoadFallbackIndexForWriting: {
                #expect(AnalysisRepositoryExecutorContext.marker == "fallback-transaction")
                await gate.wait()
            }
        )
        let peerRepository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: supportAlias,
            sourceFolderIsWritable: false
        )
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let firstCase = AnalysisCase.create(for: revision)
        let peerCase = AnalysisCase.create(for: revision)
        let map = AnalysisFolderMapDocument.create(now: Date(timeIntervalSince1970: 100))
        let firstWrite = Task {
            try await AnalysisRepositoryExecutorContext.$marker.withValue("fallback-transaction") {
                try await firstRepository.save(firstCase)
            }
        }
        await gate.waitUntilEntered()
        let peerWrite = Task { try await peerRepository.save(peerCase) }
        let mapWrite = Task { try await peerRepository.saveFolderMapDocument(map) }
        let key = support.appendingPathComponent("AnalysisCases/index.analysis.json")
            .standardizedFileURL.resolvingSymlinksInPath()
        try await waitForAnalysisStateAsync { await admission.waiterCount(for: key) == 2 }
        // Neither the queued writes nor later reads may follow a new target under another key.
        let retargetedSupport = fixture.directoryURL.appendingPathComponent("other-support", isDirectory: true)
        try FileManager.default.createDirectory(at: retargetedSupport, withIntermediateDirectories: true)
        try FileManager.default.removeItem(at: supportAlias)
        try FileManager.default.createSymbolicLink(at: supportAlias, withDestinationURL: retargetedSupport)
        await gate.open()
        #expect(try await firstWrite.value == .applicationSupport)
        #expect(try await peerWrite.value == .applicationSupport)
        #expect(try await mapWrite.value == .applicationSupport)
        #expect(Set(await peerRepository.loadAllCases().map(\.id)) == [firstCase.id, peerCase.id])
        #expect(await peerRepository.loadFolderMapDocument() == map)
        #expect(!FileManager.default.fileExists(atPath: retargetedSupport
            .appendingPathComponent("AnalysisCases").path))
    }

    @Test("cancelled fallback waiters write nothing while separate roots and local stores remain usable")
    @MainActor
    func fallbackAdmissionCancellationAndIndependentRoots() async throws {
        let fixture = try AnalysisFixture(contents: "fallback cancellation")
        defer { fixture.remove() }
        let support = fixture.directoryURL.appendingPathComponent("support", isDirectory: true)
        let gate = AnalysisRepositoryConstructionGate()
        defer { Task { await gate.open() } }
        let firstRepository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: support,
            sourceFolderIsWritable: false,
            didLoadFallbackIndexForWriting: { await gate.wait() }
        )
        let peerRepository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: support,
            sourceFolderIsWritable: false
        )
        let independentRepository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: fixture.directoryURL.appendingPathComponent("independent-support"),
            sourceFolderIsWritable: false
        )
        let localRepository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: support,
            sourceFolderIsWritable: true
        )
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let firstCase = AnalysisCase.create(for: revision)
        let cancelledCase = AnalysisCase.create(for: revision)
        let laterCase = AnalysisCase.create(for: revision)
        let firstWrite = Task { try await firstRepository.save(firstCase) }
        await gate.waitUntilEntered()
        let cancelledWrite = Task { try await peerRepository.save(cancelledCase) }
        let key = support.appendingPathComponent("AnalysisCases/index.analysis.json")
            .standardizedFileURL.resolvingSymlinksInPath()
        try await waitForAnalysisStateAsync {
            await AnalysisCaseFallbackWriteAdmission.shared.waiterCount(for: key) == 1
        }
        cancelledWrite.cancel()
        #expect(try await independentRepository.save(laterCase) == .applicationSupport)
        #expect(try await localRepository.save(laterCase) == .folderLocal)
        // An already admitted transaction must still finish its index after cancellation.
        firstWrite.cancel()
        await gate.open()
        #expect(try await firstWrite.value == .applicationSupport)
        await #expect(throws: CancellationError.self) { _ = try await cancelledWrite.value }
        #expect(try await peerRepository.save(laterCase) == .applicationSupport)
        #expect(Set(await peerRepository.loadAllCases().map(\.id)) == [firstCase.id, laterCase.id])
        #expect(!FileManager.default.fileExists(atPath: support
            .appendingPathComponent("AnalysisCases/cases")
            .appendingPathComponent("\(cancelledCase.id.uuidString.lowercased()).analysis.json").path))
    }

    @Test("a failed fallback transaction releases its index for the next writer")
    func failedFallbackTransactionReleasesAdmission() async throws {
        let fixture = try AnalysisFixture(contents: "fallback admission failure")
        defer { fixture.remove() }
        let support = fixture.directoryURL.appendingPathComponent("support", isDirectory: true)
        let failingRepository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: support,
            sourceFolderIsWritable: false,
            didLoadFallbackIndexForWriting: { throw AnalysisTestTimeout.timedOut }
        )
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let analysisCase = AnalysisCase.create(for: revision)
        await #expect(throws: AnalysisTestTimeout.self) { try await failingRepository.save(analysisCase) }
        let reopened = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: support,
            sourceFolderIsWritable: false
        )
        #expect(try await reopened.save(analysisCase) == .applicationSupport)
        guard case .exact(let persisted) = await reopened.loadMostRelevantCase(for: revision) else {
            Issue.record("Expected the next writer to persist after failed admission")
            return
        }
        #expect(persisted.id == analysisCase.id)
        #expect(persisted.source.sha256 == revision.sha256)
    }

    @Test("case enumeration preserves caller task context on the filesystem worker")
    @MainActor
    func enumerationTaskContext() async throws {
        let fixture = try AnalysisFixture(contents: "analysis executor source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let analysisCase = AnalysisCase.create(for: revision)
        let queue = DispatchSerialQueue(label: "test.analysis-repository.enumeration")
        let canonicalRoot = fixture.directoryURL.standardizedFileURL.resolvingSymlinksInPath()
        let repository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: fixture.directoryURL.appendingPathComponent("support"),
            sourceFolderIsWritable: true,
            fileIO: AnalysisCaseRepositoryFileIO(directoryContents: { url in
                #expect(queue.isIsolatingCurrentContext() == true)
                #expect(!Thread.isMainThread)
                #expect(AnalysisRepositoryExecutorContext.marker == "analysis-files")
                #expect(url == canonicalRoot.appendingPathComponent(".photo_analysis/cases", isDirectory: true))
                return try AnalysisCaseRepositoryFileIO.system.directoryContents(url)
            }, isKnownReadOnly: { _ in
                Issue.record("An explicit writable override must not probe the provider")
                return false
            }),
            filesystemQueue: queue
        )
        try await repository.save(analysisCase)
        let cases = await AnalysisRepositoryExecutorContext.$marker.withValue("analysis-files") {
            await repository.loadAllCases()
        }
        #expect(cases.map(\.id) == [analysisCase.id])
    }

    @Test("provider writability probing preserves task context and chooses the durable store", arguments: [false, true])
    @MainActor
    func writabilityTaskContext(readOnly: Bool) async throws {
        let fixture = try AnalysisFixture(contents: "analysis writable source")
        defer { fixture.remove() }
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let analysisCase = AnalysisCase.create(for: revision)
        let queue = DispatchSerialQueue(label: "test.analysis-repository.writability")
        let canonicalRoot = fixture.directoryURL.standardizedFileURL.resolvingSymlinksInPath()
        let repository = try await AnalysisCaseRepository.open(
            sourceFolderURL: fixture.directoryURL,
            applicationSupportURL: fixture.directoryURL.appendingPathComponent("support"),
            fileIO: AnalysisCaseRepositoryFileIO(
                directoryContents: AnalysisCaseRepositoryFileIO.system.directoryContents,
                isKnownReadOnly: { url in
                    #expect(queue.isIsolatingCurrentContext() == true)
                    #expect(!Thread.isMainThread)
                    #expect(AnalysisRepositoryExecutorContext.marker == "analysis-files")
                    #expect(url == canonicalRoot)
                    return readOnly
                }
            ),
            filesystemQueue: queue
        )
        let storage = try await AnalysisRepositoryExecutorContext.$marker.withValue("analysis-files") {
            try await repository.save(analysisCase)
        }
        #expect(storage == (readOnly ? .applicationSupport : .folderLocal))
        let reopened = await repository.loadMostRelevantCaseWithStorage(for: revision)
        #expect(reopened.storage == storage)
        guard case .exact(let saved) = reopened.match else {
            Issue.record("Expected the durable case to reopen from the selected store")
            return
        }
        #expect(saved.id == analysisCase.id)
    }

    @Test("repository initialization keeps its captured root when a symlink is retargeted")
    func canonicalRootCaptureRemainsStable() async throws {
        let fixture = try AnalysisFixture(contents: "analysis canonical source")
        defer { fixture.remove() }
        let manager = FileManager.default
        let link = fixture.directoryURL.appendingPathComponent("source-link", isDirectory: true)
        let other = fixture.directoryURL.appendingPathComponent("other-folder", isDirectory: true)
        try manager.createDirectory(at: other, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: link, withDestinationURL: fixture.directoryURL)
        let revision = try await SourceImageRevision.capture(at: fixture.fileURL)
        let analysisCase = AnalysisCase.create(for: revision)
        let repository = try await AnalysisCaseRepository.open(
            sourceFolderURL: link,
            applicationSupportURL: fixture.directoryURL.appendingPathComponent("support"),
            sourceFolderIsWritable: true
        )
        try manager.removeItem(at: link)
        try manager.createSymbolicLink(at: link, withDestinationURL: other)
        #expect(try await repository.save(analysisCase) == .folderLocal)
        let filename = "\(analysisCase.id.uuidString.lowercased()).analysis.json"
        #expect(manager.fileExists(atPath: fixture.directoryURL
            .appendingPathComponent(".photo_analysis/cases").appendingPathComponent(filename).path))
        #expect(!manager.fileExists(atPath: other.appendingPathComponent(".photo_analysis").path))
    }
}

private nonisolated enum AnalysisRepositoryExecutorContext {
    @TaskLocal static var marker: String?
}

private enum AnalysisInjectedSaveFailure: Error {
    case failed
}

/// Fails the next fallback write after `failNext()`, then lets writes through again.
private actor AnalysisSaveFailureInjector {
    private var remainingFailures = 0

    func failNext() { remainingFailures += 1 }

    func consume() throws {
        guard remainingFailures > 0 else { return }
        remainingFailures -= 1
        throw AnalysisInjectedSaveFailure.failed
    }
}

/// Blocks fallback writes only after `arm()`, so a test can hold one specific save in flight.
private actor AnalysisArmableSaveGate {
    private var isArmed = false
    private(set) var passCount = 0
    private let gate = AnalysisRepositoryConstructionGate()

    func arm() { isArmed = true }

    func passIfArmed() async {
        guard isArmed else { return }
        passCount += 1
        await gate.wait()
    }

    func waitUntilEntered() async { await gate.waitUntilEntered() }

    func open() async { await gate.open() }
}

private actor AnalysisRepositoryConstructionGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var hasEntered = false

    func wait() async {
        hasEntered = true
        let pending = enteredWaiters
        enteredWaiters.removeAll()
        pending.forEach { $0.resume() }
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func waitUntilEntered() async {
        if hasEntered { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private func waitForAnalysisStateAsync(
    _ condition: @MainActor () async -> Bool
) async throws {
    for _ in 0..<200 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw AnalysisTestTimeout.timedOut
}
