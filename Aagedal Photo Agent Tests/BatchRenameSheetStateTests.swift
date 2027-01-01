import CoreGraphics
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import Aagedal_Photo_Agent

@Suite("Batch rename sheet state")
struct BatchRenameSheetStateTests {
    private let root = URL(fileURLWithPath: "/rename-sheet", isDirectory: true)

    @MainActor
    @Test("Cancellation after writer quiescence reopens writers without moving files")
    func cancelledAfterQuiescence() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("old.jpg")
        let destination = folder.appendingPathComponent("new.jpg")
        try Data("image".utf8).write(to: source)
        var aborted = false
        let session = BatchRenameSheetSession(
            request: .init(folderURL: folder, items: [.init(sourceImageURL: source)]),
            environment: .init(caseSensitivity: .caseSensitive, existingURLs: [source]),
            executionQuiescence: .init(prepare: {
                withUnsafeCurrentTask { $0?.cancel() }
            }, complete: { completion in
                if case .abortedBeforeExecution = completion { aborted = true }
            }),
            planningDebounce: .zero
        )
        session.editor.components[0].literal = destination.lastPathComponent
        await session.waitForPlanning()
        let result = await Task { await session.execute() }.value
        #expect(result == nil)
        #expect(aborted)
        #expect(!session.isExecuting)
        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @MainActor
    @Test("Metadata preparation awaits durability and cancellation prevents every rename", arguments: [false, true])
    func metadataDurabilityBeforeMoves(cancel: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("old.jpg")
        let destination = folder.appendingPathComponent("new.jpg")
        let original = Data("image".utf8)
        try original.write(to: source)
        let queue = CaptionDraftPersistenceQueue(label: "rename.metadata-durability")
        let coordinator = CaptionWorkspaceFlushCoordinator(persistenceQueue: queue)
        let entered = RenamePreparationSignal()
        let release = RenamePreparationSignal()
        queue.enqueueAsync { await release.wait() }
        var completions = 0
        let session = BatchRenameSheetSession(
            request: .init(folderURL: folder, items: [.init(sourceImageURL: source)]),
            environment: .init(caseSensitivity: .caseSensitive, existingURLs: [source]),
            executionQuiescence: .init(prepare: {
                try await coordinator.prepareForTransition(hasLiveEditor: false, isCurrent: {
                    entered.signal()
                    return true
                })
            }, complete: { _ in completions += 1 }),
            planningDebounce: .zero
        )
        session.editor.components[0].literal = destination.lastPathComponent
        await session.waitForPlanning()
        let task = Task { await session.execute() }
        await entered.wait()
        #expect(session.isExecuting)
        #expect(!session.canExecute)
        #expect(try Data(contentsOf: source) == original)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(await session.execute() == nil)
        if cancel { task.cancel() }
        release.signal()
        let result = await task.value
        #expect(!coordinator.isTransitioning)
        #expect(!queue.hasPendingWork)
        #expect(!session.isExecuting)
        if cancel {
            #expect(result == nil)
            #expect(completions == 0)
            #expect(try Data(contentsOf: source) == original)
            #expect(!FileManager.default.fileExists(atPath: destination.path))
        } else {
            #expect(result?.succeeded == true)
            #expect(completions == 1)
            #expect(try Data(contentsOf: destination) == original)
        }
    }

    @MainActor
    @Test("Moving recipe components preserves values and rebuilds the filename preview")
    func reorderComponentsUpdatesPreview() async {
        let source = root.appendingPathComponent("old.jpg")
        let session = BatchRenameSheetSession(
            request: BatchRenameSheetRequest(folderURL: root, items: [RenamePlanningItem(sourceImageURL: source)]),
            environment: RenamePlanningEnvironment(caseSensitivity: .caseSensitive),
            planningDebounce: .zero
        )
        var prefix = BatchRenameEditorComponent(kind: .literal)
        prefix.literal = "photo-"
        var sequence = BatchRenameEditorComponent(kind: .sequence)
        sequence.sequenceStart = 7
        sequence.sequenceStep = 2
        sequence.sequencePadding = 3
        var suffix = BatchRenameEditorComponent(kind: .literal)
        suffix.literal = ".jpg"
        session.editor.components = [prefix, sequence, suffix]
        await session.waitForPlanning()
        #expect(session.sampleName == "photo-007.jpg")

        session.moveComponents(from: IndexSet(integer: 1), to: 0)
        await session.waitForPlanning()
        #expect(session.editor.components == [sequence, prefix, suffix])
        #expect(session.sampleName == "007photo-.jpg")

        session.moveComponents(from: IndexSet(integer: 0), to: 2)
        await session.waitForPlanning()
        #expect(session.editor.components == [prefix, sequence, suffix])
        #expect(session.sampleName == "photo-007.jpg")
    }

    @Test("Single-file sheet starts with one directly editable full filename")
    func singleFileDefault() {
        let state = BatchRenameEditorState(sourceFilenames: ["press.NEF"])

        #expect(state.components.count == 1)
        #expect(state.components.first?.kind == .literal)
        #expect(state.components.first?.literal == "press.NEF")
        let result = BatchRenameRecipeRenderer().evaluate(
            state.recipe,
            context: BatchRenameContext(originalFilename: "press.NEF")
        )
        #expect(result.proposedFilename == "press.NEF")
    }

    @Test("Batch sheet default uses visible-order sequence and preserves extensions")
    func batchDefault() {
        let state = BatchRenameEditorState(sourceFilenames: ["z.NEF", "a.jpg"])
        let renderer = BatchRenameRecipeRenderer()

        let first = renderer.evaluate(
            state.recipe,
            context: BatchRenameContext(originalFilename: "z.NEF", sequenceIndex: 0)
        )
        let second = renderer.evaluate(
            state.recipe,
            context: BatchRenameContext(originalFilename: "a.jpg", sequenceIndex: 1)
        )

        #expect(first.proposedFilename == "z-001.NEF")
        #expect(second.proposedFilename == "a-002.jpg")
    }

    @Test("Preview rows expose typed conflict detail instead of counts alone")
    func previewIssueDetail() throws {
        let source = root.appendingPathComponent("old.jpg")
        let occupied = root.appendingPathComponent("news.jpg")
        let plan = RenamePlanningService().makePlan(
            items: [RenamePlanningItem(sourceImageURL: source)],
            recipe: BatchRenameRecipe(name: "Occupied", components: [.literal("news.jpg")]),
            environment: RenamePlanningEnvironment(
                caseSensitivity: .caseInsensitive,
                existingURLs: [occupied]
            )
        )
        let row = BatchRenamePreviewRow(entry: try #require(plan.entries.first))

        #expect(row.blockingIssueCount == 1)
        #expect(row.issueText.contains("Already exists: news.jpg"))
        #expect(row.plannedName == "—")
    }

    @MainActor
    @Test("A blocked preview planner leaves the main actor responsive")
    func blockedPlannerDoesNotBlockMainActor() async {
        let gate = BlockingBatchRenamePlanBuilder()
        defer { gate.releaseAll() }
        let source = root.appendingPathComponent("old.jpg")
        let session = BatchRenameSheetSession(
            request: BatchRenameSheetRequest(
                folderURL: root,
                items: [RenamePlanningItem(sourceImageURL: source)]
            ),
            environment: RenamePlanningEnvironment(caseSensitivity: .caseSensitive),
            planningDebounce: .zero,
            planBuilder: { snapshot in gate.build(snapshot) }
        )

        await gate.waitUntilInvocation(1)

        // Reaching this main-actor assertion while the synchronous builder is still blocked is
        // the regression proof: preview CPU work cannot occupy the UI executor.
        #expect(session.isPlanning)
        #expect(session.plan == nil)
        #expect(!session.canExecute)

        gate.release(invocation: 1)
        await session.waitForPlanning()

        #expect(!session.isPlanning)
        #expect(session.plan?.entries.count == 1)
    }

    @MainActor
    @Test("A blocked filesystem snapshot leaves the main actor responsive")
    func blockedSnapshotDoesNotBlockMainActor() async {
        let gate = BlockingBatchRenameSnapshotIO(root: root)
        defer { gate.release() }
        let session = BatchRenameSheetSession(
            request: BatchRenameSheetRequest(
                folderURL: root,
                items: [RenamePlanningItem(sourceImageURL: root.appendingPathComponent("old.jpg"))]
            ),
            snapshotService: gate.service,
            planningDebounce: .zero
        )

        let preparation = Task { await session.prepareSnapshot() }
        await gate.waitUntilBlocked()

        // This assertion executes while synchronous directory enumeration is blocked inside the
        // snapshot actor, proving the filesystem read no longer occupies the UI executor.
        #expect(session.isPreparing)
        #expect(session.environment == nil)

        gate.release()
        await preparation.value
        await session.waitForPlanning()

        #expect(!session.isPreparing)
        #expect(session.environment?.existingURLs == [root.appendingPathComponent("old.jpg")])
        #expect(session.plan != nil)
    }

    @Test("Cancelled filesystem snapshots cannot publish partially collected paths")
    func cancelledSnapshotPublishesNoPartialEvidence() async {
        let gate = BlockingBatchRenameSnapshotIO(root: root)
        let service = gate.service
        let snapshotTask = Task {
            try await service.snapshot(folderURL: root)
        }

        await gate.waitUntilBlocked()
        snapshotTask.cancel()
        gate.release()

        do {
            _ = try await snapshotTask.value
            Issue.record("Expected the cancelled snapshot to throw")
        } catch is CancellationError {
            // Expected: cancellation is checked after the non-suspending filesystem read and
            // before its partial result can cross back to the caller.
        } catch {
            Issue.record("Expected CancellationError, received \(error)")
        }
    }

    @Test("Filesystem snapshot includes root and registered companion directories")
    func snapshotIncludesRegisteredCompanionDirectories() async throws {
        let localRoot = root
        let rootImage = localRoot.appendingPathComponent("old.NEF")
        let sidecarDirectory = localRoot.appendingPathComponent(".photo_metadata", isDirectory: true)
        let sidecar = sidecarDirectory.appendingPathComponent("old.json")
        let service = BatchRenamePlanningSnapshotService(
            directoryExists: { url in url == localRoot || url == sidecarDirectory },
            directoryContents: { url in
                if url == localRoot { return [rootImage] }
                if url == sidecarDirectory { return [sidecar] }
                return []
            },
            volumeIsCaseSensitive: { _ in true }
        )

        let snapshot = try await service.snapshot(folderURL: localRoot)

        #expect(snapshot.caseSensitivity == .caseSensitive)
        #expect(snapshot.existingURLs == [rootImage, sidecar])
    }

    @MainActor
    @Test("A superseded planner cannot publish stale output")
    func supersededPlannerCannotPublish() async {
        let gate = BlockingBatchRenamePlanBuilder()
        defer { gate.releaseAll() }
        let source = root.appendingPathComponent("old.jpg")
        let session = BatchRenameSheetSession(
            request: BatchRenameSheetRequest(
                folderURL: root,
                items: [RenamePlanningItem(sourceImageURL: source)]
            ),
            environment: RenamePlanningEnvironment(caseSensitivity: .caseSensitive),
            planningDebounce: .zero,
            planBuilder: { snapshot in gate.build(snapshot) }
        )

        await gate.waitUntilInvocation(1)
        session.editor.components[0].literal = "intermediate.jpg"
        await Task.yield()
        session.editor.components[0].literal = "latest.jpg"
        gate.release(invocation: 1)
        await gate.waitUntilInvocation(2)

        // The first builder deliberately ran to completion after cancellation. Its initial
        // "old.jpg" result must remain unpublished while the latest generation is pending.
        #expect(session.isPlanning)
        #expect(session.plan == nil)

        gate.release(invocation: 2)
        await session.waitForPlanning()

        #expect(!session.isPlanning)
        #expect(
            session.plan?.entries.first?.requestedDestinationImageURL?.lastPathComponent
                == "latest.jpg"
        )
    }

    @Test("Successful execution mappings project selection, last click, and manual order through cycles")
    func browserStateProjection() {
        let a = root.appendingPathComponent("A.jpg")
        let b = root.appendingPathComponent("B.jpg")
        let c = root.appendingPathComponent("C.jpg")
        let state = BatchRenameBrowserURLState(
            selectedURLs: [a, b],
            lastClickedURL: a,
            manualOrder: [c, a, b]
        )

        let projected = state.applying([
            .init(sourceURL: a, destinationURL: b),
            .init(sourceURL: b, destinationURL: a),
        ])

        #expect(projected.selectedURLs == [a, b])
        #expect(projected.lastClickedURL == b)
        #expect(projected.manualOrder == [c, b, a])
    }

    @Test("Renaming onto a name still listed in the manual order keeps each URL once")
    func renameOntoStaleManualOrderEntryDeduplicates() {
        let root = URL(fileURLWithPath: "/tmp/rename-manual-order", isDirectory: true)
        let a = root.appendingPathComponent("A.jpg")
        let b = root.appendingPathComponent("B.jpg")
        let c = root.appendingPathComponent("C.jpg")
        // B.jpg was deleted in Finder, so it is only a stale manual-order entry.
        let state = BatchRenameBrowserURLState(selectedURLs: [a], lastClickedURL: a, manualOrder: [b, c, a])

        let projected = state.applying([.init(sourceURL: a, destinationURL: b)])

        #expect(projected.manualOrder == [b, c])
        #expect(projected.selectedURLs == [b])
    }

    @Test("Rename relocation preserves cached image facts without probing the destination")
    func renameRelocationPreservesCachedImageFacts() throws {
        let fixtureRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixtureRoot) }

        let sourceURL = fixtureRoot.appendingPathComponent("before.jpg")
        let sourceSidecar = fixtureRoot.appendingPathComponent("before.xmp")
        try Data(repeating: 0x41, count: 19).write(to: sourceURL)
        try Data("sidecar".utf8).write(to: sourceSidecar)

        var source = ImageFile(url: sourceURL)
        source.starRating = .three
        source.colorLabel = .blue
        source.hasC2PA = true
        source.hasDevelopEdits = true
        source.hasPendingMetadataChanges = true
        source.pendingFieldNames = ["headline"]
        source.exifOrientation = 6
        source.personShown = ["Alex"]
        source.keywords = ["News"]
        #expect(source.fileSize == 19)
        #expect(source.sidecarModified != nil)

        // Neither destination file exists. A filesystem-backed reconstruction would therefore
        // lose its size, dates, and sidecar token; rename projection must remain purely in-memory.
        let destinationURL = fixtureRoot.appendingPathComponent("after.jpeg")
        let relocated = ImageFile(url: destinationURL, relocating: source)

        #expect(relocated.url == destinationURL)
        #expect(relocated.filename == "after.jpeg")
        #expect(relocated.filenameLowercased == "after.jpeg")
        #expect(relocated.fileType == UTType.jpeg)
        #expect(relocated.fileSize == source.fileSize)
        #expect(relocated.dateModified == source.dateModified)
        #expect(relocated.dateAdded == source.dateAdded)
        #expect(relocated.sidecarModified == source.sidecarModified)
        #expect(relocated.starRating == source.starRating)
        #expect(relocated.colorLabel == source.colorLabel)
        #expect(relocated.hasC2PA == source.hasC2PA)
        #expect(relocated.hasDevelopEdits == source.hasDevelopEdits)
        #expect(relocated.hasPendingMetadataChanges == source.hasPendingMetadataChanges)
        #expect(relocated.pendingFieldNames == source.pendingFieldNames)
        #expect(relocated.exifOrientation == source.exifOrientation)
        #expect(relocated.personShown == source.personShown)
        #expect(relocated.keywords == source.keywords)
    }

    @Test("Main-actor rename owners use the nonblocking relocation projection")
    func renameOwnersUseNonblockingRelocationProjection() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let relativePaths = [
            "ContentView.swift",
            "ViewModels/BrowserViewModel.swift",
            "ViewModels/AnalysisWorkspaceModel.swift"
        ]

        for relativePath in relativePaths {
            let sourceURL = workspace
                .appendingPathComponent("Aagedal Photo Agent", isDirectory: true)
                .appendingPathComponent(relativePath)
            let source = try String(contentsOf: sourceURL, encoding: .utf8)

            #expect(source.contains("ImageFile(url: destination, relocating: image)")
                || source.contains("ImageFile(url: newURL, relocating: image)"))
            #expect(!source.contains("ImageFile(url: destination, copyingFrom: image)"))
            #expect(!source.contains("ImageFile(url: newURL, copyingFrom: image)"))
        }
    }

    @MainActor
    @Test("A failed execution invalidates its plan until a fresh filesystem snapshot")
    func failedExecutionInvalidatesPlan() async {
        let source = root.appendingPathComponent("old.jpg")
        let request = BatchRenameSheetRequest(
            folderURL: root,
            items: [RenamePlanningItem(sourceImageURL: source)]
        )
        let session = BatchRenameSheetSession(
            request: request,
            environment: RenamePlanningEnvironment(caseSensitivity: .caseSensitive)
        )
        session.editor.components[0].literal = "new.jpg"
        await session.waitForPlanning()
        #expect(session.canExecute)

        let failure = RenameExecutionResult(
            status: .failed,
            rollbackStatus: .succeeded,
            bundles: [],
            moves: [],
            issues: [RenameExecutionIssue(
                code: .moveFailed,
                itemIndex: 0,
                artifactIdentifier: "image",
                sourceURL: source,
                destinationURL: root.appendingPathComponent("new.jpg"),
                detail: "Injected failure"
            )],
            residuals: []
        )
        session.recordExecutionResult(failure)

        #expect(session.requiresFreshSnapshotAfterFailure)
        #expect(session.plan == nil)
        #expect(!session.canExecute)
        #expect(session.executionPresentation?.recoveryMessage.contains("put back under their original names") == true)
    }

    @MainActor
    @Test("A completed filesystem transaction cannot execute its immutable plan twice")
    func completedExecutionDisablesPlan() async {
        let source = root.appendingPathComponent("old.jpg")
        let request = BatchRenameSheetRequest(
            folderURL: root,
            items: [RenamePlanningItem(sourceImageURL: source)]
        )
        let session = BatchRenameSheetSession(
            request: request,
            environment: RenamePlanningEnvironment(caseSensitivity: .caseSensitive)
        )
        session.editor.components[0].literal = "new.jpg"
        await session.waitForPlanning()
        #expect(session.canExecute)

        session.recordExecutionResult(RenameExecutionResult(
            status: .succeeded,
            rollbackStatus: .notNeeded,
            bundles: [],
            moves: [],
            issues: [],
            residuals: []
        ))

        #expect(session.hasCompletedExecution)
        #expect(!session.canExecute)
    }

    @MainActor
    @Test("Execution awaits the writer barrier before the first filesystem move")
    func executionAwaitsWriterBarrier() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("apa-rename-barrier-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("old.jpg")
        let destination = folder.appendingPathComponent("new.jpg")
        try Data("image".utf8).write(to: source)
        var events: [String] = []

        let session = BatchRenameSheetSession(
            request: BatchRenameSheetRequest(
                folderURL: folder,
                items: [RenamePlanningItem(sourceImageURL: source)]
            ),
            environment: RenamePlanningEnvironment(
                caseSensitivity: .caseSensitive,
                existingURLs: [source]
            ),
            executionQuiescence: BatchRenameExecutionQuiescence(
                prepare: {
                    events.append("barrier")
                    #expect(FileManager.default.fileExists(atPath: source.path))
                    #expect(!FileManager.default.fileExists(atPath: destination.path))
                    await Task.yield()
                },
                complete: { completion in
                    guard case .succeeded = completion else {
                        Issue.record("Expected a successful barrier completion")
                        return
                    }
                    events.append("completion")
                    #expect(throws: MCPProcessReservationError.busy) {
                        _ = try MCPProcessReservation.acquireFolder(folder)
                    }
                    #expect(!FileManager.default.fileExists(atPath: source.path))
                    #expect(FileManager.default.fileExists(atPath: destination.path))
                }
            )
        )
        session.editor.components[0].literal = destination.lastPathComponent
        await session.waitForPlanning()

        let result = await session.execute()

        #expect(result?.succeeded == true)
        #expect(events == ["barrier", "completion"])
        let released = try MCPProcessReservation.acquireFolder(folder)
        released.release()
    }

    @MainActor
    @Test("A competing folder operation refuses rename before its barrier or first move")
    func competingFolderOperationRefusesRename() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("apa-rename-peer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("old.jpg")
        let destination = folder.appendingPathComponent("new.jpg")
        let original = Data("image".utf8)
        try original.write(to: source)
        var barrierCount = 0
        var completions: [String] = []

        let session = BatchRenameSheetSession(
            request: BatchRenameSheetRequest(
                folderURL: folder,
                items: [RenamePlanningItem(sourceImageURL: source)]
            ),
            environment: RenamePlanningEnvironment(
                caseSensitivity: .caseSensitive,
                existingURLs: [source]
            ),
            executionQuiescence: BatchRenameExecutionQuiescence(
                prepare: { barrierCount += 1 },
                complete: { completion in
                    switch completion {
                    case .abortedBeforeExecution: completions.append("aborted")
                    case .succeeded: completions.append("succeeded")
                    case .executionFailed: completions.append("failed")
                    }
                }
            )
        )
        session.editor.components[0].literal = destination.lastPathComponent
        await session.waitForPlanning()

        let peer = try MCPProcessReservation.acquireFolder(folder)
        let refused = await session.execute()
        #expect(refused == nil)
        #expect(barrierCount == 1)
        #expect(completions == ["aborted"])
        #expect(session.executionGuardError?.contains("folder is busy") == true)
        #expect(try Data(contentsOf: source) == original)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        peer.release()

        await session.refreshSnapshotAfterFailure()
        session.editor.components[0].literal = destination.lastPathComponent
        await session.waitForPlanning()
        let retried = await session.execute()
        #expect(retried?.succeeded == true)
        #expect(barrierCount == 2)
        #expect(completions == ["aborted", "succeeded"])
        #expect(try Data(contentsOf: destination) == original)
    }

    @MainActor
    @Test("A writer barrier refusal prevents every filesystem move")
    func writerBarrierRefusalPreventsMoves() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("apa-rename-barrier-refusal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("old.jpg")
        let destination = folder.appendingPathComponent("new.jpg")
        try Data("image".utf8).write(to: source)
        var completionWasCalled = false

        let session = BatchRenameSheetSession(
            request: BatchRenameSheetRequest(
                folderURL: folder,
                items: [RenamePlanningItem(sourceImageURL: source)]
            ),
            environment: RenamePlanningEnvironment(
                caseSensitivity: .caseSensitive,
                existingURLs: [source]
            ),
            executionQuiescence: BatchRenameExecutionQuiescence(
                prepare: {
                    throw BatchRenameExecutionQuiescenceError.faceScan("final save failed")
                },
                complete: { _ in completionWasCalled = true }
            )
        )
        session.editor.components[0].literal = destination.lastPathComponent
        await session.waitForPlanning()

        let result = await session.execute()

        #expect(result == nil)
        #expect(!completionWasCalled)
        #expect(session.executionGuardError?.contains("Face-data writer") == true)
        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test("Failure presentation reports residual paths and never publishes success mappings")
    func failurePresentation() {
        let source = root.appendingPathComponent("old.jpg")
        let destination = root.appendingPathComponent("new.jpg")
        let temporary = root.appendingPathComponent(".aagedal-rename-temp-old.jpg")
        let result = RenameExecutionResult(
            status: .failed,
            rollbackStatus: .failed,
            bundles: [RenameExecutionBundleResult(
                itemIndex: 0,
                sourceImageURL: source,
                destinationImageURL: destination,
                artifactIdentifiers: ["image"],
                completedArtifactIdentifiers: []
            )],
            moves: [],
            issues: [],
            residuals: [RenameExecutionResidual(
                itemIndex: 0,
                artifactIdentifier: "image",
                location: .temporary,
                currentURL: temporary,
                expectedSourceURL: source,
                intendedDestinationURL: destination,
                temporaryURL: temporary,
                metadataMayContainUpdatedSourceFile: false
            )]
        )

        let presentation = BatchRenameExecutionPresentation(result: result)

        #expect(presentation.mappings.isEmpty)
        #expect(presentation.recoveryMessage.contains("couldn't be put back"))
        #expect(!presentation.canRefreshOriginalRequest)
        // The visible line names files, never full paths; paths stay behind Details.
        let line = presentation.residualDetails.first ?? ""
        #expect(line.contains("old.jpg"))
        #expect(line.contains(temporary.lastPathComponent))
        #expect(line.contains("Couldn't be put back"))
        #expect(!line.contains(root.path))
        #expect(presentation.technicalDetails.contains { $0.contains(temporary.path) && $0.contains(destination.path) })
    }

    @Test("RAW cycles keep XMP Develop settings and path-keyed app associations")
    func rawCycleReassociation() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("apa-rename-reassociation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let a = folder.appendingPathComponent("A.NEF")
        let b = folder.appendingPathComponent("B.NEF")
        try Data("raw-a".utf8).write(to: a)
        try Data("raw-b".utf8).write(to: b)

        var settingsA = CameraRawSettings()
        settingsA.exposure2012 = 0.75
        var settingsB = CameraRawSettings()
        settingsB.exposure2012 = -0.5
        let xmp = XMPSidecarService()
        try xmp.saveSidecar(metadata: IPTCMetadata(cameraRaw: settingsA), for: a)
        try xmp.saveSidecar(metadata: IPTCMetadata(cameraRaw: settingsB), for: b)

        let revisionA = try await SourceImageRevision.capture(at: a)
        let revisionB = try await SourceImageRevision.capture(at: b)

        let faceA = UUID()
        let faceB = UUID()
        try FaceDataStorageService().saveFaceData(FolderFaceData(
            folderURL: folder,
            faces: [
                DetectedFace(
                    id: faceA,
                    imageURL: a,
                    faceRect: .zero,
                    featurePrintData: Data([1]),
                    detectedAt: Date()
                ),
                DetectedFace(
                    id: faceB,
                    imageURL: b,
                    faceRect: .zero,
                    featurePrintData: Data([2]),
                    detectedAt: Date()
                ),
            ],
            groups: [],
            lastScanDate: Date(),
            scanComplete: true,
            scannedFiles: [
                a.path: FileSignature(modificationDate: Date(timeIntervalSince1970: 1), fileSize: 5),
                b.path: FileSignature(modificationDate: Date(timeIntervalSince1970: 2), fileSize: 5),
            ]
        ))

        let analysisRepository = try await AnalysisCaseRepository.open(sourceFolderURL: folder)
        let analysisA = AnalysisCase.create(for: revisionA)
        let analysisB = AnalysisCase.create(for: revisionB)
        try await analysisRepository.save(analysisA)
        try await analysisRepository.save(analysisB)

        let versionRepository = DevelopVersionCatalogRepository(
            sourceFolderURL: folder,
            applicationSupportURL: folder.appendingPathComponent("fallback", isDirectory: true)
        )
        var catalogA = DevelopVersionCatalog.create(for: revisionA)
        _ = try catalogA.createVersion(name: "A named version", settings: settingsA)
        var catalogB = DevelopVersionCatalog.create(for: revisionB)
        _ = try catalogB.createVersion(name: "B named version", settings: settingsB)
        try await versionRepository.save(catalogA)
        try await versionRepository.save(catalogB)

        let plan = RenamePlanningService().makePlan(
            items: [
                RenamePlanningItem(
                    sourceImageURL: a,
                    context: BatchRenameContext(
                        originalFilename: a.lastPathComponent,
                        metadata: [.event: b.lastPathComponent]
                    )
                ),
                RenamePlanningItem(
                    sourceImageURL: b,
                    context: BatchRenameContext(
                        originalFilename: b.lastPathComponent,
                        metadata: [.event: a.lastPathComponent]
                    )
                ),
            ],
            recipe: BatchRenameRecipe(name: "Swap", components: [.token(.metadata(.event))]),
            environment: RenamePlanningEnvironment(
                caseSensitivity: .caseSensitive,
                existingURLs: [a, b, xmp.sidecarURL(for: a), xmp.sidecarURL(for: b)]
            )
        )
        let execution = await RenameExecutionService().execute(plan)
        #expect(execution.succeeded)
        let presentation = BatchRenameExecutionPresentation(result: execution)
        let reassociation = await RenameReassociationService().reassociate(
            folderURL: folder,
            mappings: presentation.mappings
        )
        #expect(reassociation.succeeded)

        // Sidecars participate in the filesystem transaction: settings follow their RAW bytes.
        #expect(xmp.loadSidecar(for: a)?.cameraRaw?.exposure2012 == settingsB.exposure2012)
        #expect(xmp.loadSidecar(for: b)?.cameraRaw?.exposure2012 == settingsA.exposure2012)

        let faceData = try #require(FaceDataStorageService().loadFaceData(for: folder))
        #expect(faceData.faces.first(where: { $0.id == faceA })?.imageURL == b)
        #expect(faceData.faces.first(where: { $0.id == faceB })?.imageURL == a)
        #expect(Set(faceData.scannedFiles.keys) == [a.path, b.path])

        let renamedRevisionAtA = try await SourceImageRevision.capture(at: a)
        let renamedRevisionAtB = try await SourceImageRevision.capture(at: b)
        guard case .exact(let reopenedAnalysisAtA) = await analysisRepository.loadMostRelevantCase(
            for: renamedRevisionAtA
        ) else {
            Issue.record("Expected B's analysis case at A")
            return
        }
        #expect(reopenedAnalysisAtA.id == analysisB.id)
        #expect(reopenedAnalysisAtA.source.canonicalURL == a.standardizedFileURL)

        guard case .exact(let reopenedAnalysisAtB) = await analysisRepository.loadMostRelevantCase(
            for: renamedRevisionAtB
        ) else {
            Issue.record("Expected A's analysis case at B")
            return
        }
        #expect(reopenedAnalysisAtB.id == analysisA.id)
        #expect(reopenedAnalysisAtB.source.canonicalURL == b.standardizedFileURL)

        // Named Develop catalogs are content-hash keyed; no filename mutation is appropriate.
        guard case .exact(let reopenedCatalogAtA, _, _) = await versionRepository
            .loadMostRelevantCatalog(for: renamedRevisionAtA) else {
            Issue.record("Expected B's named version catalog at A")
            return
        }
        #expect(reopenedCatalogAtA.versions.first?.name == "B named version")
        guard case .exact(let reopenedCatalogAtB, _, _) = await versionRepository
            .loadMostRelevantCatalog(for: renamedRevisionAtB) else {
            Issue.record("Expected A's named version catalog at B")
            return
        }
        #expect(reopenedCatalogAtB.versions.first?.name == "A named version")
    }
}

private actor RenamePreparationSignal {
    private var signaled = false
    private var continuations: [CheckedContinuation<Void, Never>] = []
    nonisolated func signal() { Task { await publish() } }
    func wait() async {
        if signaled { return }
        await withCheckedContinuation { continuations.append($0) }
    }
    private func publish() {
        signaled = true
        let waiting = continuations
        continuations.removeAll()
        waiting.forEach { $0.resume() }
    }
}

private nonisolated final class BlockingBatchRenamePlanBuilder: @unchecked Sendable {
    private let condition = NSCondition()
    private var invocationCount = 0
    private var releasedInvocations: Set<Int> = []
    private var releasesAllInvocations = false

    func build(_ snapshot: BatchRenamePlanningSnapshot) -> RenamePlan {
        condition.lock()
        invocationCount += 1
        let invocation = invocationCount
        condition.broadcast()
        while !releasesAllInvocations, !releasedInvocations.contains(invocation) {
            if !condition.waitBounded() { break }
        }
        condition.unlock()

        return RenamePlanningService().makePlan(
            items: snapshot.items,
            recipe: snapshot.recipe,
            collisionPolicy: snapshot.collisionPolicy,
            artifactRegistry: snapshot.artifactRegistry,
            environment: snapshot.environment
        )
    }

    func waitUntilInvocation(_ expectedCount: Int) async {
        while currentInvocationCount < expectedCount {
            await Task.yield()
        }
    }

    func release(invocation: Int) {
        condition.lock()
        releasedInvocations.insert(invocation)
        condition.broadcast()
        condition.unlock()
    }

    func releaseAll() {
        condition.lock()
        releasesAllInvocations = true
        condition.broadcast()
        condition.unlock()
    }

    private var currentInvocationCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return invocationCount
    }
}

private nonisolated final class BlockingBatchRenameSnapshotIO: @unchecked Sendable {
    let root: URL
    private let condition = NSCondition()
    private var isBlocked = false
    private var isReleased = false

    init(root: URL) {
        self.root = root
    }

    var service: BatchRenamePlanningSnapshotService {
        BatchRenamePlanningSnapshotService(
            directoryExists: { [root] url in url == root },
            directoryContents: { [weak self] url in
                guard let self else { return [] }
                condition.lock()
                isBlocked = true
                condition.broadcast()
                while !isReleased {
                    if !condition.waitBounded() { break }
                }
                condition.unlock()
                return [url.appendingPathComponent("old.jpg")]
            },
            volumeIsCaseSensitive: { _ in true }
        )
    }

    func waitUntilBlocked() async {
        while !blocked {
            await Task.yield()
        }
    }

    func release() {
        condition.lock()
        isReleased = true
        condition.broadcast()
        condition.unlock()
    }

    private var blocked: Bool {
        condition.lock()
        defer { condition.unlock() }
        return isBlocked
    }
}
