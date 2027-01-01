import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum BatchRenameExecutionQuiescenceError: LocalizedError, Equatable {
    case faceScan(String)
    case analysis(String)

    var errorDescription: String? {
        switch self {
        case .faceScan(let detail):
            String(localized: "Face-data writer could not be stopped safely: \(detail)")
        case .analysis(let detail):
            String(localized: "Analysis writer could not be stopped safely: \(detail)")
        }
    }
}

struct BatchRenameExecutionQuiescence {
    enum Completion {
        case succeeded([BatchRenameExecutionPresentation.Mapping])
        case abortedBeforeExecution
        case executionFailed
    }

    let prepare: @MainActor () async throws -> Void
    let complete: @MainActor (Completion) async throws -> Void

    static let noOp = BatchRenameExecutionQuiescence(
        prepare: {},
        complete: { _ in }
    )
}

/// A value-only planning request captured on the main actor before background work starts.
/// The planner never reaches back into observable sheet state while evaluating a preview.
nonisolated struct BatchRenamePlanningSnapshot: Sendable {
    let items: [RenamePlanningItem]
    let recipe: BatchRenameRecipe
    let collisionPolicy: RenameCollisionPolicy
    let artifactRegistry: RenameArtifactRegistry
    let environment: RenamePlanningEnvironment
}

/// Serializes the synchronous, CPU-heavy planner away from the main actor. Cancellation is
/// checked on both sides of the non-suspending planner call: an in-flight calculation finishes,
/// while cancelled calculations waiting behind it are discarded before doing more work.
private actor BatchRenamePlanningWorker {
    typealias PlanBuilder = @Sendable (BatchRenamePlanningSnapshot) -> RenamePlan

    private let planBuilder: PlanBuilder

    init(planBuilder: @escaping PlanBuilder) {
        self.planBuilder = planBuilder
    }

    func makePlan(from snapshot: BatchRenamePlanningSnapshot) throws -> RenamePlan {
        try Task.checkCancellation()
        let plan = planBuilder(snapshot)
        try Task.checkCancellation()
        return plan
    }
}

@MainActor
@Observable
final class BatchRenameSheetSession {
    typealias PlanBuilder = @Sendable (BatchRenamePlanningSnapshot) -> RenamePlan

    let request: BatchRenameSheetRequest
    let artifactRegistry: RenameArtifactRegistry

    var editor: BatchRenameEditorState {
        didSet {
            if !isSwitchingRecipe {
                storeCurrentDraft()
            }
            rebuildPlan()
        }
    }
    private(set) var selectedRecipePresetID: UUID?
    private(set) var environment: RenamePlanningEnvironment?
    private(set) var plan: RenamePlan?
    private(set) var isPlanning = false
    private(set) var snapshotError: String?
    private(set) var executionGuardError: String?
    private(set) var isPreparing = false
    private(set) var isExecuting = false
    private(set) var executionPresentation: BatchRenameExecutionPresentation?
    private(set) var reassociationResult: RenameReassociationResult?
    private(set) var requiresFreshSnapshotAfterFailure = false
    private(set) var hasCompletedExecution = false
    private var adHocDraft: BatchRenameEditorState
    private var presetDrafts: [UUID: BatchRenameEditorState] = [:]
    private var presetBaselines: [UUID: BatchRenameRecipePreset] = [:]
    private var isSwitchingRecipe = false
    private let executionQuiescence: BatchRenameExecutionQuiescence
    @ObservationIgnored private let snapshotService: BatchRenamePlanningSnapshotService
    @ObservationIgnored private let planningWorker: BatchRenamePlanningWorker
    @ObservationIgnored private let planningDebounce: Duration
    @ObservationIgnored private var planningGeneration: UInt64 = 0
    @ObservationIgnored private var planningTask: Task<Void, Never>?

    init(
        request: BatchRenameSheetRequest,
        artifactRegistry: RenameArtifactRegistry = .standard,
        environment: RenamePlanningEnvironment? = nil,
        executionQuiescence: BatchRenameExecutionQuiescence = .noOp,
        snapshotService: BatchRenamePlanningSnapshotService = BatchRenamePlanningSnapshotService(),
        planningDebounce: Duration = .milliseconds(120),
        planBuilder: @escaping PlanBuilder = { snapshot in
            RenamePlanningService().makePlan(
                items: snapshot.items,
                recipe: snapshot.recipe,
                collisionPolicy: snapshot.collisionPolicy,
                artifactRegistry: snapshot.artifactRegistry,
                environment: snapshot.environment
            )
        }
    ) {
        self.request = request
        self.artifactRegistry = artifactRegistry
        self.executionQuiescence = executionQuiescence
        self.snapshotService = snapshotService
        self.planningDebounce = planningDebounce
        planningWorker = BatchRenamePlanningWorker(planBuilder: planBuilder)
        let initialEditor = BatchRenameEditorState(
            sourceFilenames: request.items.map { $0.sourceImageURL.lastPathComponent }
        )
        editor = initialEditor
        adHocDraft = initialEditor
        self.environment = environment
        if environment != nil {
            rebuildPlan()
        }
    }

    var previewRows: [BatchRenamePreviewRow] {
        plan?.entries.map(BatchRenamePreviewRow.init(entry:)) ?? []
    }

    var sampleName: String {
        previewRows.first?.requestedName ?? "—"
    }

    var canExecute: Bool {
        plan?.canExecute == true
            && plan?.entries.contains(where: { $0.disposition == .rename }) == true
            && !requiresFreshSnapshotAfterFailure
            && !hasCompletedExecution
            && executionGuardError == nil
            && !isPreparing
            && !isPlanning
            && !isExecuting
            && !editor.components.isEmpty
    }

    var issueSummary: BatchRenameIssueSummary? {
        plan.map(BatchRenameIssueSummary.init(plan:))
    }

    var hasUnsavedPresetChanges: Bool {
        guard let selectedRecipePresetID,
              let baseline = presetBaselines[selectedRecipePresetID] else { return false }
        return editor.recipe != baseline.recipe
            || editor.collisionChoice != baseline.collisionChoice
    }

    func selectRecipePreset(_ preset: BatchRenameRecipePreset) {
        storeCurrentDraft()
        let baseline = BatchRenameEditorState(
            recipe: preset.recipe,
            collisionChoice: preset.collisionChoice
        )
        presetBaselines[preset.id] = preset
        selectedRecipePresetID = preset.id
        setEditor(presetDrafts[preset.id] ?? baseline)
    }

    func useAdHocRecipe() {
        storeCurrentDraft()
        selectedRecipePresetID = nil
        setEditor(adHocDraft)
    }

    func markRecipePresetSaved(_ preset: BatchRenameRecipePreset) {
        var savedEditor = editor
        savedEditor.setRecipeName(preset.name)
        presetBaselines[preset.id] = preset
        presetDrafts[preset.id] = savedEditor
        selectedRecipePresetID = preset.id
        setEditor(savedEditor)
    }

    func synchronizeRenamedPreset(_ preset: BatchRenameRecipePreset) {
        presetBaselines[preset.id] = preset
        guard selectedRecipePresetID == preset.id else { return }
        var renamedEditor = editor
        renamedEditor.setRecipeName(preset.name)
        presetDrafts[preset.id] = renamedEditor
        setEditor(renamedEditor)
    }

    func preserveDeletedPresetAsAdHoc(id: UUID) {
        presetBaselines.removeValue(forKey: id)
        let deletedDraft = presetDrafts.removeValue(forKey: id)
        guard selectedRecipePresetID == id else { return }
        adHocDraft = deletedDraft ?? editor
        selectedRecipePresetID = nil
        setEditor(adHocDraft)
    }

    func prepareSnapshot() async {
        guard environment == nil, !isPreparing else { return }
        isPreparing = true
        snapshotError = nil
        let folderURL = request.folderURL
        let registry = artifactRegistry
        do {
            let snapshot = try await snapshotService.snapshot(
                folderURL: folderURL,
                artifactRegistry: registry
            )
            environment = snapshot
            requiresFreshSnapshotAfterFailure = false
            rebuildPlan()
        } catch is CancellationError {
            snapshotError = String(localized: "Planning was cancelled.")
        } catch {
            snapshotError = error.localizedDescription
        }
        isPreparing = false
    }

    func appendComponent(_ kind: BatchRenameEditorComponentKind) {
        editor.components.append(BatchRenameEditorComponent(kind: kind))
    }

    func moveComponents(from offsets: IndexSet, to destination: Int) {
        editor.components.move(fromOffsets: offsets, toOffset: destination)
    }

    func removeComponent(id: UUID) {
        editor.components.removeAll { $0.id == id }
    }

    func execute() async -> RenameExecutionResult? {
        guard let plan, canExecute else { return nil }
        isExecuting = true
        executionPresentation = nil
        executionGuardError = nil

        do {
            try await executionQuiescence.prepare()
        } catch {
            executionGuardError = Self.executionBarrierMessage(for: error)
            isExecuting = false
            return nil
        }

        let flushOutcome = await DevelopVersionFlushCoordinator.shared.flush(.imageNavigation)
        if Task.isCancelled || flushOutcome != .succeeded {
            if case .failed(let message) = flushOutcome {
                executionGuardError = String(localized: "Named Develop changes could not be saved before rename: \(message)")
            } else {
                executionGuardError = String(localized: "Rename was cancelled before any files were moved.")
            }
            do {
                try await executionQuiescence.complete(.abortedBeforeExecution)
            } catch {
                executionGuardError = [
                    executionGuardError,
                    Self.executionBarrierMessage(for: error),
                ].compactMap { $0 }.joined(separator: " ")
            }
            isExecuting = false
            return nil
        }
        // The Develop flush above may acquire a photo lease. Hold the exclusive folder
        // lease from execution preflight through moves, rollback and reassociation.
        let reservation: MCPProcessReservationLease
        do {
            reservation = try MCPProcessReservation.acquireFolder(request.folderURL)
        } catch {
            executionGuardError = String(localized: "This folder is busy with another task, such as a face scan or metadata save. When it finishes, refresh the preview and try again.")
            do {
                try await executionQuiescence.complete(.abortedBeforeExecution)
            } catch {
                executionGuardError = [
                    executionGuardError,
                    Self.executionBarrierMessage(for: error),
                ].compactMap { $0 }.joined(separator: " ")
            }
            isExecuting = false
            return nil
        }
        defer { reservation.release() }
        let result = await RenameExecutionService().execute(plan)
        recordExecutionResult(result)
        if result.succeeded {
            let presentation = BatchRenameExecutionPresentation(result: result)
            var reassociation = await RenameReassociationService().reassociate(
                folderURL: request.folderURL,
                mappings: presentation.mappings
            )
            do {
                try await executionQuiescence.complete(.succeeded(presentation.mappings))
            } catch {
                reassociation = RenameReassociationResult(
                    faceReferenceCount: reassociation.faceReferenceCount,
                    analysisCaseCount: reassociation.analysisCaseCount,
                    voiceMemoCompanionCount: reassociation.voiceMemoCompanionCount,
                    issues: reassociation.issues + [RenameReassociationIssue(
                        subsystem: .imageAnalysis,
                        detail: Self.executionBarrierMessage(for: error)
                    )]
                )
            }
            reassociationResult = reassociation
        } else {
            do {
                try await executionQuiescence.complete(.executionFailed)
            } catch {
                executionGuardError = Self.executionBarrierMessage(for: error)
            }
        }
        isExecuting = false
        return result
    }

    func refreshSnapshotAfterFailure() async {
        invalidatePlanning(clearPlan: true)
        environment = nil
        snapshotError = nil
        await prepareSnapshot()
    }

    /// Kept separate from filesystem execution so stale-plan invalidation is directly testable.
    func recordExecutionResult(_ result: RenameExecutionResult) {
        executionPresentation = BatchRenameExecutionPresentation(result: result)
        if result.succeeded {
            hasCompletedExecution = true
            return
        }
        requiresFreshSnapshotAfterFailure = true
        invalidatePlanning(clearPlan: true)
        environment = nil
    }

    private func rebuildPlan() {
        guard let environment else {
            invalidatePlanning(clearPlan: true)
            return
        }
        executionPresentation = nil
        executionGuardError = nil
        planningGeneration &+= 1
        let generation = planningGeneration
        planningTask?.cancel()
        isPlanning = true

        let snapshot = BatchRenamePlanningSnapshot(
            items: request.items,
            recipe: editor.recipe,
            collisionPolicy: editor.collisionChoice.policy,
            artifactRegistry: artifactRegistry,
            environment: environment
        )
        let worker = planningWorker
        let debounce = planningDebounce
        planningTask = Task { [weak self] in
            do {
                if debounce > .zero {
                    try await Task.sleep(for: debounce)
                }
                let candidate = try await worker.makePlan(from: snapshot)
                try Task.checkCancellation()
                guard let self, planningGeneration == generation else { return }
                plan = candidate
                isPlanning = false
                planningTask = nil
            } catch {
                guard let self, planningGeneration == generation else { return }
                isPlanning = false
                planningTask = nil
            }
        }
    }

    /// Deterministic synchronization point for tests and non-UI callers. Production UI observes
    /// `isPlanning` and never waits for preview planning on the main actor.
    func waitForPlanning() async {
        while isPlanning {
            let generation = planningGeneration
            let task = planningTask
            await task?.value
            if generation == planningGeneration { return }
        }
    }

    private func invalidatePlanning(clearPlan: Bool) {
        planningGeneration &+= 1
        planningTask?.cancel()
        planningTask = nil
        isPlanning = false
        if clearPlan {
            plan = nil
        }
    }

    private func storeCurrentDraft() {
        if let selectedRecipePresetID {
            presetDrafts[selectedRecipePresetID] = editor
        } else {
            adHocDraft = editor
        }
    }

    private func setEditor(_ editor: BatchRenameEditorState) {
        isSwitchingRecipe = true
        self.editor = editor
        isSwitchingRecipe = false
    }

    private static func executionBarrierMessage(for error: Error) -> String {
        if let description = (error as? LocalizedError)?.errorDescription,
           !description.isEmpty {
            return description
        }
        return error.localizedDescription.isEmpty
            ? String(localized: "The rename safety barrier could not complete.")
            : error.localizedDescription
    }
}

struct BatchRenameSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var session: BatchRenameSheetSession
    @State private var recipeLibrary = BatchRenameRecipeLibraryModel()
    @State private var executionTask: Task<Void, Never>?
    @State private var recipeNamePrompt: RecipeNamePrompt?
    @State private var proposedRecipeName = ""
    @State private var confirmsRecipeDelete = false

    private enum RecipeNamePrompt: Equatable {
        case save
        case duplicate
        case rename

        var title: String {
            switch self {
            case .save: String(localized: "Save Rename Recipe")
            case .duplicate: String(localized: "Duplicate Rename Recipe")
            case .rename: String(localized: "Rename Recipe")
            }
        }
    }

    let onSuccess: (BatchRenameExecutionPresentation, RenameReassociationResult) -> Void
    let onFailureOrCancellation: (RenameExecutionResult) -> Void

    init(
        request: BatchRenameSheetRequest,
        executionQuiescence: BatchRenameExecutionQuiescence = .noOp,
        onSuccess: @escaping (BatchRenameExecutionPresentation, RenameReassociationResult) -> Void,
        onFailureOrCancellation: @escaping (RenameExecutionResult) -> Void
    ) {
        _session = State(initialValue: BatchRenameSheetSession(
            request: request,
            executionQuiescence: executionQuiescence
        ))
        self.onSuccess = onSuccess
        self.onFailureOrCancellation = onFailureOrCancellation
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HSplitView {
                recipeEditor
                    .frame(minWidth: 330, idealWidth: 380, maxWidth: 460)
                preview
                    .frame(minWidth: 560)
            }
            Divider()
            footer
        }
        .frame(minWidth: 940, idealWidth: 1080, minHeight: 640, idealHeight: 760)
        .accessibilityIdentifier("batchRename.workspace")
        .task { await session.prepareSnapshot() }
        .task {
            await recipeLibrary.loadIfNeeded()
            if session.selectedRecipePresetID == nil,
               let persistedSelection = recipeLibrary.selectedPreset {
                // `selectRecipePreset` first records the current ad-hoc draft, so even edits made
                // while the catalog was loading remain available under Ad Hoc.
                session.selectRecipePreset(persistedSelection)
            }
        }
        .onDisappear { executionTask?.cancel() }
        .alert(
            recipeNamePrompt?.title ?? String(localized: "Rename Recipe"),
            isPresented: Binding(
                get: { recipeNamePrompt != nil },
                set: { if !$0 { recipeNamePrompt = nil } }
            )
        ) {
            TextField("Recipe name", text: $proposedRecipeName)
            Button("Cancel", role: .cancel) { recipeNamePrompt = nil }
            Button(recipeNamePrompt == .rename ? String(localized: "Rename") : String(localized: "Save")) {
                performRecipeNameAction()
            }
            .disabled(proposedRecipeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("Recipe names are unique. Presets contain filename rules only.")
        }
        .confirmationDialog(
            "Delete \(selectedPreset?.name ?? String(localized: "this rename recipe"))?",
            isPresented: $confirmsRecipeDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Recipe", role: .destructive) { deleteSelectedRecipe() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The saved preset is removed. Your current editor values remain available as an ad-hoc recipe.")
        }
        .alert("Rename Recipe Error", isPresented: Binding(
            get: { recipeLibrary.errorMessage != nil },
            set: { if !$0 { recipeLibrary.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { recipeLibrary.errorMessage = nil }
        } message: {
            Text(recipeLibrary.errorMessage ?? String(localized: "Unknown error"))
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text(session.request.items.count == 1 ? String(localized: "Rename File") : String(localized: "Batch Rename"))
                    .font(.title2.weight(.semibold))
                Text(session.request.items.count == 1
                    ? String(localized: "1 selected file · recipe order follows the visible browser sort")
                    : String(localized: "\(session.request.items.count) selected files · recipe order follows the visible browser sort"))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if session.isPreparing {
                ProgressView()
                    .controlSize(.small)
                Text("Inspecting paths…")
                    .foregroundStyle(.secondary)
            } else if session.isPlanning {
                ProgressView()
                    .controlSize(.small)
                Text(session.plan == nil ? String(localized: "Building preview…") : String(localized: "Updating preview…"))
                    .foregroundStyle(.secondary)
            } else if let environment = session.environment {
                Label(
                    environment.caseSensitivity == .caseSensitive
                        ? String(localized: "Case-sensitive volume")
                        : String(localized: "Case-insensitive volume"),
                    systemImage: "externaldrive"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(18)
    }

    private var recipeEditor: some View {
        @Bindable var editableSession = session

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Filename Recipe")
                    .font(.headline)
                Spacer()
                if recipeLibrary.isBusy {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            HStack(spacing: 8) {
                Picker("Preset", selection: presetSelection) {
                    Text("Ad Hoc").tag(UUID?.none)
                    ForEach(recipeLibrary.presets) { preset in
                        Text(preset.name).tag(Optional(preset.id))
                    }
                }

                Menu {
                    Button("Save as New…") {
                        proposedRecipeName = ""
                        recipeNamePrompt = .save
                    }
                    Button("Update Saved Recipe") { updateSelectedRecipe() }
                        .disabled(selectedPreset == nil)
                    Button("Duplicate…") {
                        proposedRecipeName = selectedPreset.map { String(localized: "\($0.name) Copy", comment: "Default name for a duplicated rename recipe") } ?? ""
                        recipeNamePrompt = .duplicate
                    }
                    .disabled(selectedPreset == nil)
                    Button("Rename…") {
                        proposedRecipeName = selectedPreset?.name ?? ""
                        recipeNamePrompt = .rename
                    }
                    .disabled(selectedPreset == nil)
                    Divider()
                    Button("Import…", action: importRecipe)
                    Button("Export…", action: exportSelectedRecipe)
                        .disabled(selectedPreset == nil)
                    Divider()
                    Button("Delete…", role: .destructive) {
                        confirmsRecipeDelete = true
                    }
                    .disabled(selectedPreset == nil)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .help("Manage rename recipes")
                .accessibilityLabel("Manage rename recipes")
            }

            if session.hasUnsavedPresetChanges {
                Label("This preset has unsaved edits", systemImage: "pencil.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            List {
                ForEach($editableSession.editor.components.identifiedElements(), id: \.wrappedValue.id) { $component in
                    componentRow(component: $component)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }
                .onMove { offsets, destination in
                    session.moveComponents(from: offsets, to: destination)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .accessibilityLabel("Filename recipe components")

            Menu {
                ForEach(BatchRenameEditorComponentKind.allCases, id: \.self) { kind in
                    Button(kind.displayName) { session.appendComponent(kind) }
                }
            } label: {
                Label("Add Component", systemImage: "plus")
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Live sample")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(session.sampleName)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(2)
            }

            Picker("Name conflicts", selection: $editableSession.editor.collisionChoice) {
                ForEach(BatchRenameCollisionChoice.allCases, id: \.self) { choice in
                    Text(choice.displayName).tag(choice)
                }
            }

            Text("To preserve the file extension, include a Text component containing a dot (.) followed by Extension.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(18)
    }

    private func componentRow(component: Binding<BatchRenameEditorComponent>) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 24)
                    .help("Drag to reorder component")
                    .accessibilityLabel("Drag to reorder component")
                Picker("Component", selection: component.kind) {
                    ForEach(BatchRenameEditorComponentKind.allCases, id: \.self) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .labelsHidden()
                Spacer()
                Button {
                    session.removeComponent(id: component.wrappedValue.id)
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.plain)
                .help("Remove component")
                .accessibilityLabel(
                    "Remove \(component.wrappedValue.kind.displayName) component"
                )
            }

            switch component.wrappedValue.kind {
            case .literal:
                TextField("Text", text: component.literal)
                    .textFieldStyle(.roundedBorder)
            case .sequence:
                HStack(alignment: .top) {
                    sequenceField("Start", value: component.sequenceStart)
                    sequenceField("Step", value: component.sequenceStep)
                    sequenceField("Minimum digits", value: component.sequencePadding)
                }
                Text("Start is the first number; Step is added for each file. Minimum digits adds leading zeros: 3 makes 7 → 007. Values 0 and 1 both leave 7 as 7; longer numbers are never shortened.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .captureDate:
                TextField("Date format", text: component.dateFormat)
                    .textFieldStyle(.roundedBorder)
                Picker("Fallback", selection: component.captureDateFallback) {
                    Text("None").tag(BatchRenameCaptureDateFallback.none)
                    Text("File creation").tag(BatchRenameCaptureDateFallback.fileCreation)
                    Text("File modification").tag(BatchRenameCaptureDateFallback.fileModification)
                }
            case .fileCreationDate, .fileModificationDate:
                TextField("Date format", text: component.dateFormat)
                    .textFieldStyle(.roundedBorder)
            case .metadata:
                Picker("Field", selection: component.metadataField) {
                    ForEach(BatchRenameMetadataField.allCases, id: \.self) { field in
                        Text(metadataFieldName(field)).tag(field)
                    }
                }
            case .originalExtension:
                Text("Outputs the extension without its dot, for example jpg. Place a Text component containing . immediately before this component.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .originalFilename, .originalStem, .jobTitle, .importTitle:
                EmptyView()
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
    }

    private func sequenceField(_ title: LocalizedStringKey, value: Binding<Int>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(title, value: value, format: .number)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(title)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Preview")
                    .font(.headline)
                Spacer()
                if let plan = session.plan {
                    Text("\(plan.entries.count) rows")
                        .foregroundStyle(.secondary)
                }
                if session.isPlanning, session.plan != nil {
                    ProgressView()
                        .controlSize(.small)
                    Text("Updating…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let error = session.snapshotError {
                ContentUnavailableView(
                    "Could Not Build Preview",
                    systemImage: "exclamationmark.triangle",
                    description: Text(error)
                )
            } else if session.isPreparing || session.plan == nil {
                Spacer()
                HStack {
                    Spacer()
                    ProgressView(
                        session.isPreparing
                            ? String(localized: "Inspecting current filenames and associated files…")
                            : String(localized: "Building rename preview…")
                    )
                    Spacer()
                }
                Spacer()
            } else {
                previewList

                planSummary
            }

            if let error = session.executionGuardError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.caption)
                Button("Refresh Preview from Disk") {
                    Task { await session.refreshSnapshotAfterFailure() }
                }
                .disabled(session.isPreparing)
            }

            if let presentation = session.executionPresentation {
                if presentation.status != .succeeded {
                    executionFailure(presentation)
                } else if let result = session.reassociationResult, !result.succeeded {
                    reassociationFailure(result)
                }
            }
        }
        .padding(18)
    }

    private var previewList: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                Text("Current name")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("New name")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("Status")
                    .frame(width: 92, alignment: .leading)
            }
            .font(.caption.weight(.semibold))
            .padding(10)
            .background(.quaternary.opacity(0.45))

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(session.previewRows) { row in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .top, spacing: 12) {
                                Text(row.oldName)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(row.plannedName)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(statusText(row))
                                    .foregroundStyle(row.blockingIssueCount > 0 ? .red : (row.warningIssueCount > 0 ? .orange : .secondary))
                                    .frame(width: 92, alignment: .leading)
                            }
                            // The planner can adjust a recipe result to resolve a name conflict.
                            // Keep the actual destination primary and disclose that adjustment only
                            // when needed, rather than dedicating a column to duplicate filenames.
                            if row.requestedName != row.plannedName {
                                Text("Recipe result: \(row.requestedName)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if !row.issueText.isEmpty {
                                Text(row.issueText)
                                    .font(.caption)
                                    .foregroundStyle(row.blockingIssueCount > 0 ? .red : .secondary)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(row.id.isMultiple(of: 2) ? Color.primary.opacity(0.035) : .clear)
                        Divider()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var planSummary: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let summary = session.issueSummary {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), alignment: .leading)], alignment: .leading, spacing: 6) {
                    summaryBadge("\(summary.blockingCount) blockers", color: summary.blockingCount > 0 ? .red : .secondary)
                    summaryBadge("\(summary.warningCount) warnings", color: summary.warningCount > 0 ? .orange : .secondary)
                    summaryBadge("\(summary.conflictCount) conflicts", color: .secondary)
                    summaryBadge("\(summary.missingValueCount) missing", color: .secondary)
                    summaryBadge("\(summary.invalidFilenameCount) invalid", color: .secondary)
                    summaryBadge("\(summary.caseWarningCount) case-only", color: .secondary)
                }
            }
            if let artifacts = session.plan?.associatedArtifactSummary, !artifacts.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 12) {
                        ForEach(artifacts, id: \.identifier) { artifact in
                            Text("\(RenameArtifactRegistry.localizedDisplayName(identifier: artifact.identifier, fallback: artifact.displayName)): \(artifact.presentCount) present, \(artifact.renamedCount) move")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    private func executionFailure(_ presentation: BatchRenameExecutionPresentation) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 7) {
                Label(presentation.headline, systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Text(presentation.recoveryMessage)
                ForEach(presentation.issueDetails, id: \.self) { Text($0).font(.caption) }
                ForEach(presentation.residualDetails, id: \.self) { Text($0).font(.caption) }
                if !presentation.technicalDetails.isEmpty {
                    DisclosureGroup("Details") {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(presentation.technicalDetails, id: \.self) {
                                Text($0)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.caption)
                }
                if presentation.canRefreshOriginalRequest {
                    Button("Refresh Preview from Disk") {
                        Task { await session.refreshSnapshotAfterFailure() }
                    }
                    .disabled(session.isPreparing)
                } else {
                    Text("Close this sheet, check the files in the folder, then select them and open Rename again.")
                        .font(.caption.weight(.semibold))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 150)
        .padding(10)
        .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
    }

    private static func subsystemLabel(_ subsystem: RenameReassociationIssue.Subsystem) -> String {
        switch subsystem {
        case .faceData: return String(localized: "Face data")
        case .imageAnalysis: return String(localized: "Image analysis")
        case .voiceMemoCompanion: return String(localized: "Voice memo link")
        }
    }

    private func reassociationFailure(_ result: RenameReassociationResult) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("Files renamed, but some app data wasn't updated", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            Text("Your files have their new names. Close Rename and check the items below. Don't run this rename again.")
            ForEach(result.issues, id: \.subsystem) { issue in
                Text("\(Self.subsystemLabel(issue.subsystem)): \(issue.detail)")
                    .font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
    }

    private var footer: some View {
        HStack {
            if session.isExecuting {
                ProgressView()
                    .controlSize(.small)
                Text("Moving image bundles safely…")
                    .foregroundStyle(.secondary)
            } else if session.isPlanning {
                ProgressView()
                    .controlSize(.small)
                Text("Updating the rename preview…")
                    .foregroundStyle(.secondary)
            } else if session.hasCompletedExecution {
                Text("Rename completed; this plan cannot be run again")
                    .foregroundStyle(.secondary)
            } else if session.plan?.canExecute == false {
                Label("Resolve blocking preview issues before renaming", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            } else if session.plan?.canExecute == true && !session.canExecute {
                Text("Change the recipe to produce at least one new filename")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(session.isExecuting ? String(localized: "Cancel Rename") : String(localized: "Close")) {
                if session.isExecuting {
                    executionTask?.cancel()
                } else {
                    dismiss()
                }
            }
            .keyboardShortcut(.cancelAction)

            Button("Rename") { startExecution() }
                .keyboardShortcut(.defaultAction)
                .disabled(!session.canExecute)
        }
        .padding(18)
    }

    private func startExecution() {
        executionTask?.cancel()
        executionTask = Task {
            guard let result = await session.execute() else { return }
            let presentation = BatchRenameExecutionPresentation(result: result)
            if result.succeeded {
                let reassociation = session.reassociationResult ?? .noChanges
                onSuccess(presentation, reassociation)
                if reassociation.succeeded { dismiss() }
            } else {
                onFailureOrCancellation(result)
            }
        }
    }

    private func statusText(_ row: BatchRenamePreviewRow) -> String {
        if row.blockingIssueCount > 0 { return String(localized: "Blocked (\(row.blockingIssueCount))") }
        if row.warningIssueCount > 0 { return String(localized: "Warning (\(row.warningIssueCount))") }
        switch row.disposition {
        case .rename: return String(localized: "Rename", comment: "Rename preview status: the file will be renamed")
        case .unchanged: return String(localized: "Unchanged")
        case .skipped: return String(localized: "Skipped")
        case .blocked: return String(localized: "Blocked")
        }
    }

    private func summaryBadge(_ text: LocalizedStringKey, color: Color) -> some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
    }

    private var selectedPreset: BatchRenameRecipePreset? {
        guard let id = session.selectedRecipePresetID else { return nil }
        return recipeLibrary.presets.first { $0.id == id }
    }

    private var presetSelection: Binding<UUID?> {
        Binding(
            get: { session.selectedRecipePresetID },
            set: { id in
                guard let id else {
                    session.useAdHocRecipe()
                    return
                }
                Task {
                    if let preset = await recipeLibrary.select(id) {
                        session.selectRecipePreset(preset)
                    }
                }
            }
        )
    }

    private func performRecipeNameAction() {
        let action = recipeNamePrompt
        let name = proposedRecipeName
        recipeNamePrompt = nil
        Task {
            switch action {
            case .save:
                if let preset = await recipeLibrary.create(name: name, from: session.editor) {
                    session.markRecipePresetSaved(preset)
                }
            case .duplicate:
                guard let id = session.selectedRecipePresetID else { return }
                if let preset = await recipeLibrary.duplicate(id: id, name: name) {
                    session.selectRecipePreset(preset)
                }
            case .rename:
                guard let id = session.selectedRecipePresetID else { return }
                if let preset = await recipeLibrary.rename(id: id, to: name) {
                    session.synchronizeRenamedPreset(preset)
                }
            case nil:
                break
            }
        }
    }

    private func updateSelectedRecipe() {
        guard let id = session.selectedRecipePresetID else { return }
        Task {
            if let preset = await recipeLibrary.update(id: id, from: session.editor) {
                session.markRecipePresetSaved(preset)
            }
        }
    }

    private func deleteSelectedRecipe() {
        guard let id = session.selectedRecipePresetID else { return }
        Task {
            if await recipeLibrary.delete(id: id) {
                session.preserveDeletedPresetAsAdHoc(id: id)
            }
        }
    }

    private func importRecipe() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = String(localized: "Choose a versioned rename-recipe JSON file.")
        guard panel.runModal() == .OK, let source = panel.url else { return }
        Task {
            if let preset = await recipeLibrary.importPreset(from: source) {
                session.selectRecipePreset(preset)
            }
        }
    }

    private func exportSelectedRecipe() {
        guard let preset = selectedPreset else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "\(safeFilename(preset.name)).rename-recipe.json"
        panel.message = String(localized: "Export a portable rename recipe. Existing files are not overwritten.")
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        Task { await recipeLibrary.export(id: preset.id, to: destination) }
    }

    private func safeFilename(_ value: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\")
        let result = value.components(separatedBy: forbidden)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? "Rename Recipe" : result
    }

    private func metadataFieldName(_ field: BatchRenameMetadataField) -> String {
        switch field {
        case .title: String(localized: "Title")
        case .creator: String(localized: "Creator")
        case .creatorJobTitle: String(localized: "Creator job title")
        case .jobID: String(localized: "Job ID")
        case .event: String(localized: "Event")
        case .city: String(localized: "City")
        case .country: String(localized: "Country")
        case .countryCode: String(localized: "Country code")
        case .cameraMake: String(localized: "Camera make")
        case .cameraModel: String(localized: "Camera model")
        case .cameraSerial: String(localized: "Camera serial")
        case .rating: String(localized: "Rating")
        case .colorLabel: String(localized: "Color label")
        }
    }
}
