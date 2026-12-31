import SwiftUI
import AppKit
import Observation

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

/// One quick dictation into the description. It outlives the popover: the mic icon stops it,
/// closing the popover stops it, and the text is inserted when transcription finishes even if
/// the popover is gone by then. Only Cancel (Esc) throws the recording away.
@MainActor @Observable
final class DescriptionQuickDictation {
    let dictation = DescriptionDictationModel()
    var isPopoverShown = false
    private(set) var source: DescriptionTranscriptionSource?
    /// Stop was pressed and the transcript should be inserted when it arrives.
    private(set) var stopRequested = false
    /// Recording has started once for this source, so a reopened popover does not start again.
    private(set) var autoStartConsumed = false
    var errorMessage: String?
    private(set) var heardNothing = false
    @ObservationIgnored private var insert: ((String, DescriptionTranscriptionSource) -> Bool)?

    init() {
        dictation.onTranscriptionFinished = { [weak self] in self?.finish() }
    }

    var isRecording: Bool { dictation.isRecording }
    var isTranscribing: Bool { stopRequested && dictation.isWorking }

    /// Opens the popover for a new dictation; it starts recording once the provider is ready.
    func begin(_ source: DescriptionTranscriptionSource,
               insert: @escaping (String, DescriptionTranscriptionSource) -> Bool) {
        if dictation.isRecording || dictation.isWorking { dictation.cancel() }
        self.source = source
        self.insert = insert
        stopRequested = false
        autoStartConsumed = false
        errorMessage = nil
        heardNothing = false
        isPopoverShown = true
    }

    func startRecording() {
        guard source != nil, !dictation.isRecording, !dictation.isWorking else { return }
        autoStartConsumed = true
        stopRequested = false
        errorMessage = nil
        heardNothing = false
        dictation.start()
    }

    /// Stops recording; the text is inserted when transcription finishes.
    func stop() {
        guard dictation.isRecording else { return }
        stopRequested = true
        dictation.stopAndTranscribe()
    }

    /// Throws the recording (or transcription) away.
    func cancel() {
        stopRequested = false
        dictation.cancel()
        isPopoverShown = false
    }

    /// The popover closed some other way than Cancel: a recording counts as done.
    func popoverClosed() {
        if dictation.isRecording {
            stop()
        } else if dictation.isWorking && !stopRequested {
            // Still starting the microphone: nothing was said yet.
            dictation.cancel()
        }
    }

    private func finish() {
        guard stopRequested else { return }
        stopRequested = false
        if dictation.errorMessage != nil {
            isPopoverShown = true
            return
        }
        let text = dictation.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let source else {
            heardNothing = true
            isPopoverShown = true
            return
        }
        if insert?(text, source) == true {
            isPopoverShown = false
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            errorMessage = String(localized: "The selected photo changed while recording, so the text was copied to the clipboard instead of inserted.")
            isPopoverShown = true
        }
    }
}

/// The small popover over the description's mic icon: recording state, the language and model
/// in use, and the transcription settings one click away.
struct DescriptionTranscriptionView: View {
    let session: DescriptionQuickDictation
    @State private var whisperSetup = FFmpegWhisperSetupModel.shared
    @State private var managedWhisper = ManagedWhisperSetupModel.shared
    @State private var showsSettings = false
    @State private var hasCheckedReadiness = false

    private var dictation: DescriptionDictationModel { session.dictation }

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
            if let message = session.errorMessage ?? dictation.errorMessage ?? managedWhisper.errorMessage {
                Text(message).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if session.heardNothing {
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
        .onDisappear { session.popoverClosed() }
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
            .help(showsSettings ? String(localized: "Hide transcription settings") : String(localized: "Change provider, model or language"))
            .accessibilityLabel("Transcription settings")
            actionButtons
        }
    }

    @ViewBuilder
    private var stateIndicator: some View {
        if dictation.isRecording {
            Image(systemName: "waveform")
                .foregroundStyle(.red)
                .symbolEffect(.variableColor.iterative, options: .repeating)
                .frame(width: 20)
        } else if dictation.isWorking || isChecking || managedWhisper.isDownloading {
            ProgressView().controlSize(.small).frame(width: 20)
        } else {
            Image(systemName: "mic").foregroundStyle(.secondary).frame(width: 20)
        }
    }

    private var stateTitle: String {
        if dictation.isRecording { return String(localized: "Listening…") }
        if dictation.isWorking { return session.isTranscribing ? String(localized: "Transcribing…") : String(localized: "Starting…") }
        if managedWhisper.isDownloading { return String(localized: "Downloading model…") }
        if isChecking { return String(localized: "Getting ready…") }
        if !isReady { return String(localized: "Set up transcription") }
        return String(localized: "Ready to record")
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
            return String(localized: "\(WhisperTranscriptionLanguage.title(for: whisperSetup.language)) · Custom Whisper")
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        if dictation.isRecording {
            Button { session.stop() } label: {
                Image(systemName: "stop.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.red)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.defaultAction)
            .help("Stop and insert the text (Return, or click the mic again)")
            .accessibilityLabel("Stop and insert")
            cancelButton
        } else if dictation.isWorking {
            cancelButton
        } else {
            Button { session.startRecording() } label: {
                Image(systemName: "record.circle")
                    .font(.title2)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.defaultAction)
            .disabled(!isReady || isChecking || managedWhisper.isDownloading)
            .help("Record (Return)")
            .accessibilityLabel("Record")
            Button { session.isPopoverShown = false } label: {
                Image(systemName: "xmark.circle")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.cancelAction)
            .help("Close (Esc)")
            .accessibilityLabel("Close")
        }
    }

    private var cancelButton: some View {
        Button { session.cancel() } label: {
            Image(systemName: "xmark.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .keyboardShortcut(.cancelAction)
        .help("Cancel without inserting (Esc)")
        .accessibilityLabel("Cancel")
    }

    // MARK: - Settings

    private var settingsPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Provider", selection: Bindable(whisperSetup).choice) {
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
        Picker("Language", selection: Bindable(dictation).localeIdentifier) {
            ForEach(dictation.availability?.supportedLocales ?? [], id: \.identifier) { locale in
                Text(Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier)
                    .tag(locale.identifier)
            }
        }
        .disabled(dictation.isRecording || dictation.isWorking)
        .onChange(of: dictation.localeIdentifier) { _, newValue in
            whisperSetup.appleSpeechLocaleIdentifier = newValue
            Task { await dictation.refresh() }
        }
        if let availability = dictation.availability, availability.status != .installed {
            HStack(spacing: 8) {
                Text(availability.status == .needsDownload
                     ? String(localized: "Download this speech language first.")
                     : String(localized: "This speech language is not ready. Check Transcription Settings."))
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

        WhisperLanguagePicker(selection: Bindable(whisperSetup).language)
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
        WhisperLanguagePicker(selection: Bindable(whisperSetup).language)
            .disabled(dictation.isWorking)
        if !isReady {
            Text("Set up the custom FFmpeg Whisper files and consent in Transcription Settings, or pick another provider.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Readiness

    /// Restores the saved provider, checks whether it can record, and starts recording the
    /// first time it can for this dictation.
    private func checkReadiness() async {
        if !hasCheckedReadiness { await whisperSetup.restoreSelections() }
        if !whisperSetup.appleSpeechLocaleIdentifier.isEmpty,
           dictation.localeIdentifier != whisperSetup.appleSpeechLocaleIdentifier {
            dictation.localeIdentifier = whisperSetup.appleSpeechLocaleIdentifier
        }
        switch whisperSetup.choice {
        case .whisper: await managedWhisper.refresh()
        case .appleSpeech: await dictation.refresh()
        case .customWhisper: break
        }
        guard !Task.isCancelled else { return }
        hasCheckedReadiness = true
        if !session.autoStartConsumed, isReady { session.startRecording() }
    }
}
