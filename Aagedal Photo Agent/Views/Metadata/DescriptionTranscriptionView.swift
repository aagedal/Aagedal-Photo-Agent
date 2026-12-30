import SwiftUI
import AppKit

/// Captures the editor before recording so a transcript cannot land in another photo's text.
struct DescriptionTranscriptionSource: Identifiable {
    let id = UUID()
    let imageURL: URL
    let editorLoadID: UUID?
    let originalDescription: String
    /// The description's cursor or selection when the mic was clicked, if the description had
    /// focus. The transcript goes there; without one it is appended.
    var insertionRange: NSRange? = nil
}

/// Quick dictation for the description: recording starts as soon as the popover opens (when the
/// selected provider is ready), and Stop transcribes and inserts the text at the cursor. The
/// popover stays small and shows which language and model are in use, with the settings one
/// click away.
struct DescriptionTranscriptionView: View {
    let source: DescriptionTranscriptionSource
    /// Inserts the transcript into the description. False when the photo or editor changed.
    let insert: (String) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var dictation = DescriptionDictationModel()
    @State private var whisperSetup = FFmpegWhisperSetupModel.shared
    @State private var managedWhisper = ManagedWhisperSetupModel.shared
    @State private var showsSettings = false
    @State private var hasCheckedReadiness = false
    @State private var hasAutoStarted = false
    @State private var errorMessage: String?
    @State private var heardNothing = false
    /// Set when Stop was pressed, so "Transcribing…" is not shown while the microphone starts,
    /// and so only a finished transcription is inserted.
    @State private var recordingHasStopped = false

    private var isReady: Bool {
        switch whisperSetup.choice {
        case .appleSpeech: dictation.availability?.status == .installed
        case .whisper: managedWhisper.isReady
        case .customWhisper: whisperSetup.isReady && whisperSetup.executionConsent
        }
    }

    private var isChecking: Bool {
        !hasCheckedReadiness || managedWhisper.isRefreshing || whisperSetup.isPreparing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            statusRow
            if showsSettings || (hasCheckedReadiness && !isReady && !isChecking) {
                settingsPanel
            }
            if let message = errorMessage ?? dictation.errorMessage ?? managedWhisper.errorMessage {
                Text(message).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if heardNothing {
                Text("Nothing was heard. Try again a little closer to the microphone.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(width: 320)
        .fixedSize(horizontal: false, vertical: true)
        .task(id: whisperSetup.choice.rawValue + ":" + managedWhisper.selectedModelID) {
            await checkReadiness()
        }
        .onChange(of: whisperSetup.appleSpeechLocaleIdentifier) { _, newValue in
            if dictation.localeIdentifier != newValue { dictation.localeIdentifier = newValue }
        }
        .onChange(of: dictation.isWorking) { _, working in
            guard !working, !dictation.isRecording else { return }
            finishIfTranscribed()
        }
        .onDisappear { dictation.cancel() }
    }

    // MARK: - Status

    private var statusRow: some View {
        HStack(spacing: 8) {
            stateIndicator
            VStack(alignment: .leading, spacing: 1) {
                Text(stateTitle).font(.callout.weight(.medium))
                Text(settingsSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            Button {
                showsSettings.toggle()
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help(showsSettings ? "Hide transcription settings" : "Change provider, model or language")
            .accessibilityLabel("Transcription settings")
            actionButtons
        }
    }

    @ViewBuilder
    private var stateIndicator: some View {
        if dictation.isRecording {
            Image(systemName: "mic.fill")
                .foregroundStyle(.red)
                .symbolEffect(.pulse, options: .repeating)
                .frame(width: 18)
        } else if dictation.isWorking || isChecking || managedWhisper.isDownloading {
            ProgressView().controlSize(.small).frame(width: 18)
        } else {
            Image(systemName: "mic").foregroundStyle(.secondary).frame(width: 18)
        }
    }

    private var stateTitle: String {
        if dictation.isRecording { return "Listening…" }
        if dictation.isWorking { return recordingHasStopped ? "Transcribing…" : "Starting…" }
        if managedWhisper.isDownloading { return "Downloading model…" }
        if isChecking { return "Getting ready…" }
        if !isReady { return "Set up transcription" }
        return "Ready to record"
    }

    private var settingsSummary: String {
        switch whisperSetup.choice {
        case .appleSpeech:
            let locale = dictation.localeIdentifier
            let language = Locale.current.localizedString(forIdentifier: locale) ?? locale
            return "\(language) · Apple Speech"
        case .whisper:
            return "\(WhisperTranscriptionLanguage.title(for: whisperSetup.language)) · \(managedWhisper.selectedModel.title)"
        case .customWhisper:
            return "\(WhisperTranscriptionLanguage.title(for: whisperSetup.language)) · Custom Whisper"
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        if dictation.isRecording {
            Button("Stop") { stop() }
                .keyboardShortcut(.defaultAction)
                .help("Stop and insert the text (Return)")
            Button("Cancel") { cancel() }
                .keyboardShortcut(.cancelAction)
        } else if dictation.isWorking {
            Button("Cancel") { cancel() }
                .keyboardShortcut(.cancelAction)
        } else {
            Button("Record") { startRecording() }
                .keyboardShortcut(.defaultAction)
                .disabled(!isReady || isChecking || managedWhisper.isDownloading)
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
    }

    // MARK: - Settings

    private var settingsPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Provider", selection: $whisperSetup.choice) {
                ForEach(VoiceMemoTranscriptionProviderChoice.allCases, id: \.rawValue) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            .disabled(dictation.isRecording || dictation.isWorking || managedWhisper.isDownloading)

            switch whisperSetup.choice {
            case .appleSpeech: appleSpeechSettings
            case .whisper: whisperSettings
            case .customWhisper: customWhisperSettings
            }
        }
        .controlSize(.small)
        .padding(10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private var appleSpeechSettings: some View {
        Picker("Language", selection: $dictation.localeIdentifier) {
            ForEach(dictation.availability?.supportedLocales ?? [], id: \.identifier) { locale in
                Text(Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier)
                    .tag(locale.identifier)
            }
        }
        .disabled(dictation.isRecording || dictation.isWorking)
        .onChange(of: dictation.localeIdentifier) { _, _ in
            Task { await dictation.refresh() }
        }
        if let availability = dictation.availability, availability.status != .installed {
            HStack(spacing: 8) {
                Text(availability.status == .needsDownload
                     ? "Download this speech language first."
                     : "This speech language is not ready. Check Transcription Settings.")
                    .font(.caption).foregroundStyle(.secondary)
                if availability.status == .needsDownload {
                    Button("Download") { dictation.downloadLanguage() }
                        .disabled(dictation.isWorking)
                }
            }
        }
    }

    @ViewBuilder
    private var whisperSettings: some View {
        Picker("Model", selection: Binding(
            get: { managedWhisper.selectedModelID },
            set: { managedWhisper.selectModel($0) }
        )) {
            if !managedWhisper.downloadedModels.isEmpty {
                Section("Downloaded") {
                    ForEach(managedWhisper.downloadedModels) { model in
                        Text(model.title).tag(model.id)
                    }
                }
            }
            // A model can only be swapped for one that is already here while recording.
            if !managedWhisper.downloadableModels.isEmpty && !dictation.isRecording {
                Section("Available to Download") {
                    ForEach(managedWhisper.downloadableModels) { model in
                        Text("\(model.title) (\(ByteCountFormatter.string(fromByteCount: model.byteCount, countStyle: .file)))")
                            .tag(model.id)
                    }
                }
            }
        }
        .disabled(dictation.isWorking || managedWhisper.isDownloading || managedWhisper.isRefreshing)

        WhisperLanguagePicker(selection: $whisperSetup.language)
            .disabled(dictation.isWorking)

        if managedWhisper.isDownloading {
            HStack(spacing: 8) {
                ProgressView(value: managedWhisper.progress).frame(maxWidth: 140)
                Text(managedWhisper.progress, format: .percent.precision(.fractionLength(0)))
                    .font(.caption).foregroundStyle(.secondary)
                Button("Cancel") { managedWhisper.cancelDownload() }
            }
        } else if !managedWhisper.isReady && !managedWhisper.isRefreshing {
            HStack(spacing: 8) {
                Text("This model isn't downloaded yet.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Download Model") { managedWhisper.downloadSelectedModel() }
            }
        }
    }

    @ViewBuilder
    private var customWhisperSettings: some View {
        WhisperLanguagePicker(selection: $whisperSetup.language)
            .disabled(dictation.isWorking)
        if !isReady {
            Text("Set up the custom FFmpeg Whisper files and consent in Transcription Settings, or pick another provider.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Flow

    /// Restores the saved provider, checks whether it can record, and starts recording the
    /// first time it can.
    private func checkReadiness() async {
        if !hasCheckedReadiness { await whisperSetup.restoreSelections() }
        if dictation.localeIdentifier != whisperSetup.appleSpeechLocaleIdentifier,
           !whisperSetup.appleSpeechLocaleIdentifier.isEmpty {
            dictation.localeIdentifier = whisperSetup.appleSpeechLocaleIdentifier
        }
        switch whisperSetup.choice {
        case .whisper: await managedWhisper.refresh()
        case .appleSpeech: await dictation.refresh()
        case .customWhisper: break
        }
        guard !Task.isCancelled else { return }
        hasCheckedReadiness = true
        if !hasAutoStarted, isReady { startRecording() }
    }

    private func startRecording() {
        guard !dictation.isRecording, !dictation.isWorking else { return }
        hasAutoStarted = true
        recordingHasStopped = false
        errorMessage = nil
        heardNothing = false
        dictation.start()
    }

    private func stop() {
        recordingHasStopped = true
        dictation.stopAndTranscribe()
    }

    private func cancel() {
        recordingHasStopped = false
        dictation.cancel()
    }

    /// Runs when transcription work ends: inserts the text and closes, or explains why not.
    private func finishIfTranscribed() {
        guard recordingHasStopped else { return }
        recordingHasStopped = false
        guard dictation.errorMessage == nil else { return }
        let text = dictation.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            heardNothing = true
            return
        }
        if insert(text) {
            dismiss()
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            errorMessage = "The selected photo changed while recording, so the text was copied to the clipboard instead of inserted."
        }
    }
}
