import SwiftUI
import UniformTypeIdentifiers

struct DescriptionAssistantModelSetupView: View {
    @State private var setup = DescriptionAssistantModelSetup.shared
    @State private var presets = DescriptionAssistantPresets.load()
    var body: some View {
        Section("Description Model") {
            Picker("Provider", selection: $setup.provider) {
                ForEach(DescriptionAssistantProvider.allCases) { Text($0.title).tag($0) }
            }.disabled(setup.isInstalling)
                .accessibilityIdentifier("descriptionAssistant.provider")
            if setup.provider == .appleFoundationModels {
                Text("Uses Apple’s on-device model for text editing (and image-based drafts on macOS 27 or later). Requires an eligible Mac, Apple Intelligence enabled, and Apple’s model ready. Availability and language support depend on this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
                Text(setup.appleAvailability.message).font(.caption)
                    .accessibilityIdentifier("descriptionAssistant.apple.availability")
                if setup.appleAvailability.isAvailable {
                    Text("Supported caption languages: \(DescriptionAssistantLanguage.allCases.filter { setup.appleSupportedLanguages.contains($0) }.map(\.displayName).joined(separator: ", "))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button("Check Availability") { setup.refreshAppleAvailability() }
                    .accessibilityIdentifier("descriptionAssistant.apple.refresh")
            } else {
                Picker("Installed model", selection: Binding(
                    get: {
                        guard let path = setup.directory?.path,
                              setup.availableModels.contains(where: { $0.url.path == path }) else { return "" }
                        return path
                    },
                    set: { path in
                        guard let model = setup.availableModels.first(where: { $0.url.path == path }) else { return }
                        do { try setup.select(model.url) }
                        catch { setup.reportError(error.localizedDescription) }
                    }
                )) {
                    Text("Select a model").tag("")
                    ForEach(setup.availableModels) { model in
                        Text(model.title).tag(model.url.path)
                    }
                }
                .disabled(setup.availableModels.isEmpty || setup.isInstalling)
                .accessibilityIdentifier("descriptionAssistant.existingModels")
                HStack {
                    Button("Refresh Models") {
                        setup.refreshDownloadedModels()
                        setup.refreshDiscoveredModels()
                    }.disabled(setup.isDiscovering)
                    if setup.isDiscovering { ProgressView().controlSize(.small) }
                }
                Text("Choose a model already on this Mac. Download models or add an existing GGUF file or MLX folder in Settings → Description Models.")
                    .font(.caption).foregroundStyle(.secondary)
                if let message = setup.message {
                    Text(message).font(.caption).textSelection(.enabled)
                        .foregroundStyle(setup.messageIsError ? .red : .primary)
                }
            }
        }
        Section("Description Presets") {
            Picker("Preset", selection: $presets.selectedID) {
                ForEach(DescriptionAssistantBuiltInPreset.allCases) { preset in
                    Text(preset.title).tag(preset.id)
                }
                ForEach(presets.custom) { preset in
                    Text(preset.name).tag(preset.id)
                }
            }
            .accessibilityIdentifier("descriptionAssistant.preset")
            if let index = presets.selectedCustomIndex {
                TextField("Preset name", text: $presets.custom[index].name)
                    .accessibilityIdentifier("descriptionAssistant.preset.name")
                TextEditor(text: $presets.custom[index].prompt).frame(minHeight: 140)
                    .accessibilityLabel("Custom description prompt")
            } else {
                Text(presets.selectedPrompt).textSelection(.enabled)
                    .font(.callout)
            }
            HStack {
                Button("New Custom Preset") {
                    presets.add(name: String(localized: "Custom preset"), prompt: DescriptionAssistantRequest.defaultEditorialPrompt)
                }
                Button("Duplicate Preset") {
                    presets.add(name: String(localized: "\(presets.selectedTitle) copy", comment: "Name of a duplicated description preset"), prompt: presets.selectedPrompt)
                }
                if presets.selectedCustomIndex != nil {
                    Button("Delete Preset", role: .destructive) { presets.deleteSelectedCustom() }
                }
            }
            Text("The selected preset is used for individual and batch suggestions. Custom presets save automatically. Language is selected separately. Agency-inspired presets are style guidance. All presets retain factual safeguards. Duplicate a built-in preset to edit it.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onChange(of: presets) { _, library in library.save() }
        .onAppear {
            presets = DescriptionAssistantPresets.load()
            presets.save()
            setup.refreshDownloadedModels()
            setup.refreshDiscoveredModels()
            setup.refreshAppleAvailability()
        }
    }
}

struct DescriptionAssistantModelDownloadsView: View {
    @State private var setup = DescriptionAssistantModelSetup.shared
    @State private var downloadModel: DescriptionAssistantDownloadModel = .recommended
    @State private var choosingModel = false
    @State private var choosingMLX = false
    @State private var modelPendingRemoval: DescriptionAssistantDownloadModel?

    var body: some View {
        Form {
            Section("Download Description Models") {
                Text("Optional local models for text editing. After downloading, select a model in Settings → Description Assistant.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Model", selection: $downloadModel) {
                    ForEach(DescriptionAssistantDownloadModel.allCases) { model in
                        Text(model.title).tag(model)
                    }
                }.disabled(setup.isInstalling)
                Text(downloadModel.purpose).font(.caption).foregroundStyle(.secondary)
                Text(downloadModel.memoryGuidance).font(.caption).foregroundStyle(.secondary)
                if downloadModel.hasMemoryWarning() {
                    Label("This Mac has less than the recommended RAM. Generation may be slow or run out of memory.", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                if setup.downloadedModels.contains(downloadModel) {
                    HStack {
                        Label("Downloaded", systemImage: "checkmark.circle")
                        Spacer()
                        Button("Remove Downloaded Model…", role: .destructive) {
                            modelPendingRemoval = downloadModel
                        }
                        .disabled(setup.isInstalling)
                    }
                } else {
                    Button("Download Model (\(downloadModel.downloadSize))") { setup.install(downloadModel) }
                        .disabled(setup.isInstalling)
                        .accessibilityIdentifier("descriptionAssistant.download")
                }
                if setup.isInstalling {
                    ProgressView(value: setup.progress)
                    Button("Cancel Download") { setup.cancelInstall() }
                }
                if let message = setup.message {
                    Text(message).font(.caption).textSelection(.enabled)
                        .foregroundStyle(setup.messageIsError ? .red : .primary)
                }
                Link("Model and license", destination: downloadModel.sourceURL)
                Text("Downloads use 4-bit quantization and run locally with the included llama.cpp runtime and Metal on Apple Silicon.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Models Already on This Mac") {
                Text("Description Assistant also finds instruction GGUF models and converted MLX folders in shared model caches. For other locations, choose an existing file or folder here.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Choose GGUF…") { choosingModel = true }.disabled(setup.isInstalling)
                Button("Choose MLX Folder…") { choosingMLX = true }.disabled(setup.isInstalling)
                Text("Choosing a file or folder makes it the active local model. Write from image requires a vision-capable MLX model; GGUF downloads support text editing.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { setup.refreshDownloadedModels() }
        .alert(
            "Remove \(modelPendingRemoval?.title ?? String(localized: "Model"))?",
            isPresented: Binding(
                get: { modelPendingRemoval != nil },
                set: { if !$0 { modelPendingRemoval = nil } }
            ),
            presenting: modelPendingRemoval
        ) { model in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) {
                Task { await setup.removeDownloaded(model) }
            }
        } message: { model in
            Text("The \(model.downloadSize) model file Photo Agent downloaded is deleted from this Mac. Copies in shared model caches and files you chose yourself are not affected. You can download it again later.")
        }
        .fileImporter(isPresented: $choosingModel, allowedContentTypes: [UTType(filenameExtension: "gguf") ?? .data]) { result in
            do { try setup.select(result.get()) }
            catch { setup.reportError(error.localizedDescription) }
        }
        .fileImporter(isPresented: $choosingMLX, allowedContentTypes: [.folder]) { result in
            do { try setup.select(result.get()) }
            catch { setup.reportError(error.localizedDescription) }
        }
    }
}

struct DescriptionAssistantView: View {
    let source: DescriptionAssistantRequest
    let compact: Bool
    /// Checks and applies to the editor's captured load, never whichever photo is selected later.
    let apply: (DescriptionAssistantProposal, String) -> Bool
    /// Opens Settings → Description Assistant when the caller can reach the Settings window.
    let openSettings: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var setup = DescriptionAssistantModelSetup.shared
    @State private var action: DescriptionAssistantAction = .grammar
    @AppStorage(UserDefaultsKeys.descriptionAssistantLanguage, store: AppDefaults.store)
    private var language: DescriptionAssistantLanguage = .systemDefault()
    @State private var draftDescription: String
    @State private var reportingNotes = ""
    @State private var includePeople = false
    @State private var people: [CaptionConfirmedPerson] = []
    @State private var loadingPeople = true
    @State private var faceNotice: String?
    @State private var proposal: DescriptionAssistantProposal?
    @State private var reviewedText = ""
    @State private var errorMessage: String?
    @State private var generationTask: Task<Void, Never>?
    @State private var showSetup = false

    init(source: DescriptionAssistantRequest, compact: Bool = false, openSettings: (() -> Void)? = nil,
         apply: @escaping (DescriptionAssistantProposal, String) -> Bool) {
        self.source = source
        self.compact = compact
        self.openSettings = openSettings
        self.apply = apply
        _draftDescription = State(initialValue: source.originalDescription)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: compact ? 10 : 16) {
                HStack {
                    Text("Description Assistant").font(compact ? .headline : .title2)
                    Spacer()
                    if !compact { Button("Model Setup") { showSetup.toggle() } }
                }
                if !compact && (showSetup || setup.backend == nil) {
                    Form { DescriptionAssistantModelSetupView() }
                        .formStyle(.grouped).frame(height: 390)
                }
                Picker("Language", selection: $language) {
                    ForEach(DescriptionAssistantLanguage.allCases) { Text($0.displayName).tag($0) }
                }.accessibilityIdentifier("descriptionAssistant.language")
                    .disabled(generationTask != nil)
                if !compact {
                    DisclosureGroup("Image context and reporting notes") {
                        Text("Uses an upright image of up to two megapixels, headline, dates, event, places, people, organisations and keywords from the captured metadata. Review these facts before applying.")
                            .font(.caption).foregroundStyle(.secondary)
                        DisclosureGroup("Editorial metadata supplied") {
                            Text(source.metadata.summary).font(.caption).textSelection(.enabled)
                        }
                        Text("Reporting notes — optional").font(.headline)
                        TextEditor(text: $reportingNotes).frame(height: 80)
                            .accessibilityLabel("Reporting notes")
                            .disabled(generationTask != nil)
                    }
                    Toggle("Append named people from left to right", isOn: $includePeople)
                        .disabled(loadingPeople || people.isEmpty || generationTask != nil)
                    if loadingPeople { ProgressView("Loading face context…") }
                    else if !people.isEmpty {
                        Text(people.map(\.name).joined(separator: " → "))
                            .font(.caption).textSelection(.enabled)
                        Text("Order uses the upright original photo. Unnamed and excluded faces are omitted; review identities before applying.")
                            .font(.caption).foregroundStyle(.secondary)
                        if let faceNotice {
                            Text(faceNotice).font(.caption).foregroundStyle(.secondary)
                        }
                    } else { Text(faceNotice ?? String(localized: "No named faces are available for this photo.")) .font(.caption).foregroundStyle(.secondary) }
                }
                if !compact || proposal == nil {
                    Text("Source description").font(.headline)
                    TextEditor(text: $draftDescription).frame(height: compact ? 100 : 80)
                        .accessibilityLabel("Source description")
                        .disabled(generationTask != nil)
                }
                HStack {
                    ForEach(DescriptionAssistantAction.allCases) { candidate in
                        Button(candidate.displayName) { generate(action: candidate) }
                            .disabled(generationTask != nil || loadingPeople || setup.isInstalling
                                || setup.generationIssue(for: language, action: candidate) != nil
                                || (candidate != .writeFromImage && draftDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                            .help(setup.generationIssue(for: language, action: candidate) ?? candidate.displayName)
                            .accessibilityIdentifier("descriptionAssistant.action.\(candidate)")
                    }
                }
                if proposal != nil {
                    Text("Suggested description — review and edit").font(.headline)
                    TextEditor(text: $reviewedText).frame(minHeight: 130)
                        .accessibilityLabel("Suggested description")
                }
                if let issue = setup.generationIssue(for: language, action: action) {
                    Text(issue).font(.caption).foregroundStyle(.secondary)
                }
                if compact && setup.backend == nil {
                    HStack {
                        Text("Configure a description model in Settings → Description Assistant.")
                            .font(.caption).foregroundStyle(.secondary)
                        if let openSettings {
                            Button("Open Settings…") {
                                generationTask?.cancel()
                                openSettings()
                            }
                            .controlSize(.small)
                            .accessibilityIdentifier("descriptionAssistant.openSettings")
                        }
                    }
                }
                if let errorMessage { Text(errorMessage).foregroundStyle(.red).textSelection(.enabled) }
                HStack {
                    Button("Close") { generationTask?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    if generationTask != nil {
                        ProgressView().controlSize(.small)
                        Button("Cancel Generation") { generationTask?.cancel() }
                    }
                    Button("Apply to Description") {
                        guard let proposal else { return }
                        if apply(proposal, reviewedText) { dismiss() }
                        else { errorMessage = String(localized: "The selected photo or metadata changed. Close this window and generate a new suggestion.") }
                    }
                    .disabled(proposal == nil || generationTask != nil || reviewedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(compact ? 16 : 24)
        }.frame(width: compact ? 480 : 720, height: compact ? 400 : 820)
        // A click outside the compact popover must not throw away a running generation or a
        // suggestion under review; Close and Apply remain the explicit ways out.
        .interactiveDismissDisabled(generationTask != nil || proposal != nil)
        .task {
            setup.refreshAppleAvailability()
            if setup.backend == nil { showSetup = true }
            if source.originalDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { action = .writeFromImage }
            if compact { loadingPeople = false }
            else { await loadPeople() }
        }
        .onDisappear { generationTask?.cancel() }
    }

    private func loadPeople() async {
        defer { loadingPeople = false }
        let context = await DescriptionAssistantFaceContext.load(
            for: source.imageURL, developSettings: source.developSettings
        )
        guard !Task.isCancelled else { return }
        people = context.people
        faceNotice = context.notice
    }

    private func generate(action: DescriptionAssistantAction) {
        guard let backend = setup.backend, setup.generationIssue(for: language, action: action) == nil,
              generationTask == nil, !loadingPeople, !setup.isInstalling else { return }
        self.action = action
        errorMessage = nil
        proposal = nil
        reviewedText = ""
        let request = DescriptionAssistantRequest(imageURL: source.imageURL, editorLoadID: source.editorLoadID,
            originalDescription: source.originalDescription, action: action, language: language,
            sourceDescription: draftDescription, people: includePeople ? people : [], metadata: source.metadata, reportingNotes: reportingNotes)
        generationTask = Task {
            defer { generationTask = nil }
            do {
                let result = try await DescriptionAssistantService.shared.generate(request, backend: backend)
                try Task.checkCancellation()
                proposal = result
                reviewedText = result.text
            } catch is CancellationError { errorMessage = String(localized: "Generation cancelled.") }
            catch { errorMessage = error.localizedDescription }
        }
    }
}

/// Captures a fixed selection and stages reviewed captions through the existing metadata queue.
struct BatchDescriptionAssistantView: View {
    @Environment(\.openSettingsDestination) private var openSettingsDestination
    let urls: [URL]
    @Bindable var browser: BrowserViewModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage(UserDefaultsKeys.descriptionAssistantLanguage, store: AppDefaults.store)
    private var language: DescriptionAssistantLanguage = .systemDefault()
    @State private var action: DescriptionAssistantAction = .wording
    @State private var proposals: [DescriptionAssistantProposal] = []
    @State private var reviewed: [UUID: String] = [:]
    @State private var messages: [String] = []
    @State private var completed = 0
    @State private var task: Task<Void, Never>?
    @State private var setup = DescriptionAssistantModelSetup.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Description Assistant — \(urls.count) Photos").font(.title2)
            Text("Suggestions use each photo’s current description and the selected preset in Settings. Write from image also uses its image and editorial metadata. Review each result before queuing it for saving.")
                .font(.caption).foregroundStyle(.secondary)
            Picker("Language", selection: $language) {
                ForEach(DescriptionAssistantLanguage.allCases) { Text($0.displayName).tag($0) }
            }.accessibilityIdentifier("descriptionAssistant.language")
                .disabled(task != nil)
            HStack {
                ForEach(DescriptionAssistantAction.allCases) { candidate in
                    Button(candidate.displayName) { generate(action: candidate) }
                        .disabled(task != nil || setup.isInstalling || !proposals.isEmpty
                            || setup.generationIssue(for: language, action: candidate) != nil)
                        .help(setup.generationIssue(for: language, action: candidate) ?? candidate.displayName)
                        .accessibilityIdentifier("descriptionAssistant.action.\(candidate)")
                }
            }
            Text("Provider: " + setup.provider.title).font(.caption)
            if let issue = setup.generationIssue(for: language, action: action) {
                HStack(alignment: .firstTextBaseline) {
                    Text(issue).font(.caption).foregroundStyle(.secondary)
                    if let openSettingsDestination {
                        Button("Description Models…") {
                            dismiss()
                            openSettingsDestination(.descriptionModels)
                        }
                        .controlSize(.small)
                        .accessibilityIdentifier("descriptionAssistant.batch.openSettings")
                    }
                }
            }
            if task != nil { ProgressView(value: Double(completed), total: Double(urls.count)) }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(proposals) { proposal in
                        Text(proposal.request.imageURL.lastPathComponent).font(.headline)
                        Text(proposal.request.originalDescription).font(.caption).textSelection(.enabled)
                        TextEditor(text: Binding(get: { reviewed[proposal.id] ?? proposal.text },
                                                 set: { reviewed[proposal.id] = $0 })).frame(height: 100)
                        Button("Queue Reviewed Description") { apply(proposal) }.disabled(task != nil)
                    }
                    ForEach(Array(messages.enumerated()), id: \.offset) { _, message in
                        Text(message).font(.caption).textSelection(.enabled)
                    }
                }
            }
            HStack {
                Button("Close") { task?.cancel(); dismiss() }
                Spacer()
                if task != nil {
                    Text("\(completed) of \(urls.count)")
                    Button("Cancel Generation") { task?.cancel() }
                }
            }
        }.padding(24).frame(width: 740, height: 620)
            .onAppear { setup.refreshAppleAvailability() }
            .onDisappear { task?.cancel() }
    }

    private func generate(action: DescriptionAssistantAction) {
        guard let backend = setup.backend, setup.generationIssue(for: language, action: action) == nil,
              task == nil, !setup.isInstalling, proposals.isEmpty else { return }
        self.action = action
        let prompt = DescriptionAssistantPresets.load().selectedPrompt
        completed = 0
        messages = []
        task = Task {
            defer { task = nil }
            for url in urls {
                do {
                    try Task.checkCancellation()
                    await browser.prepareMetadataReviewEditor(for: url)
                    guard let editor = browser.metadataReviewEditor(for: url) else {
                        messages.append(String(localized: "\(url.lastPathComponent): Could not load metadata."))
                        completed += 1
                        continue
                    }
                    var metadata = editor.draft
                    for (field, text) in editor.textBuffers { field.setReviewTextValue(text, in: &metadata) }
                    let request = DescriptionAssistantRequest(imageURL: url, editorLoadID: editor.id,
                        originalDescription: browser.metadataReviewText(for: .description, imageURL: url),
                        action: action, language: language, metadata: DescriptionAssistantMetadata(metadata), editorialPrompt: prompt)
                    let proposal = try await DescriptionAssistantService.shared.generate(request, backend: backend)
                    try Task.checkCancellation()
                    proposals.append(proposal)
                } catch is CancellationError { break }
                catch { messages.append("\(url.lastPathComponent): \(error.localizedDescription)") }
                completed += 1
            }
        }
    }

    private func apply(_ proposal: DescriptionAssistantProposal) {
        let url = proposal.request.imageURL
        let text = reviewed[proposal.id] ?? proposal.text
        do {
            guard try browser.queueReviewedDescription(proposal, text: text) else {
                messages.append(String(localized: "\(url.lastPathComponent): Metadata changed or is unavailable. Generate a fresh suggestion."))
                return
            }
            proposals.removeAll { $0.id == proposal.id }
            messages.append(String(localized: "\(url.lastPathComponent): Description queued for saving."))
        } catch { messages.append("\(url.lastPathComponent): \(error.localizedDescription)") }
    }
}
