import SwiftUI

/// Captures the editor before recording so a transcript cannot replace another photo's text.
struct DescriptionTranscriptionSource: Identifiable {
    let id = UUID()
    let imageURL: URL
    let editorLoadID: UUID?
    let originalDescription: String
}

struct DescriptionTranscriptionView: View {
    let source: DescriptionTranscriptionSource
    var compact = false
    let apply: (String) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var dictation = DescriptionDictationModel()
    @State private var whisperSetup = FFmpegWhisperSetupModel.shared
    @State private var managedWhisper = ManagedWhisperSetupModel.shared
    @State private var reviewedText = ""
    @State private var errorMessage: String?

    private var controlsDisabled: Bool {
        dictation.isRecording || dictation.isWorking || managedWhisper.isDownloading
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Transcribe Description").font(compact ? .headline : .title2)
            if !compact { Text(source.imageURL.lastPathComponent).font(.caption).foregroundStyle(.secondary) }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !compact && !source.originalDescription.isEmpty {
                        DisclosureGroup("Current description") {
                            Text(source.originalDescription).textSelection(.enabled)
                        }
                    }
                    dictationPanel
                }
            }
            if let errorMessage { Text(errorMessage).foregroundStyle(.red).font(.caption) }
            HStack {
                Button("Close") { dictation.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Apply to Description") {
                    if apply(reviewedText) { dismiss() }
                    else { errorMessage = "The selected photo or description changed. Close this window and start again." }
                }
                .buttonStyle(.borderedProminent)
                .disabled(dictation.isWorking || dictation.isRecording
                    || reviewedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("descriptionTranscription.apply")
            }
        }
        .padding(compact ? 16 : 24)
        .frame(width: compact ? 440 : 620, height: compact ? 380 : 520)
        .onChange(of: dictation.transcript) { _, text in reviewedText = text }
        .task { await whisperSetup.restoreSelections() }
        .task(id: whisperSetup.choice.rawValue + ":" + managedWhisper.selectedModelID) {
            if whisperSetup.choice == .whisper {
                await managedWhisper.refresh()
            } else if whisperSetup.choice == .appleSpeech {
                await dictation.refresh()
            }
        }
        .onChange(of: whisperSetup.appleSpeechLocaleIdentifier) { _, newValue in
            if dictation.localeIdentifier != newValue {
                dictation.localeIdentifier = newValue
            }
        }
        .onDisappear { dictation.cancel() }
    }

    private var isDictationWhisperReady: Bool {
        whisperSetup.choice == .whisper ? managedWhisper.isReady
            : whisperSetup.isReady && whisperSetup.executionConsent
    }

    private var dictationPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Quick provider, model, and language controls directly in the popover.
            VStack(alignment: .leading, spacing: 8) {
                Picker("Provider", selection: $whisperSetup.choice) {
                    ForEach(VoiceMemoTranscriptionProviderChoice.allCases, id: \.rawValue) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                .disabled(controlsDisabled)

                if whisperSetup.choice == .appleSpeech {
                    Picker("Language", selection: $dictation.localeIdentifier) {
                        ForEach(dictation.availability?.supportedLocales ?? [], id: \.identifier) { locale in
                            Text(Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier)
                                .tag(locale.identifier)
                        }
                    }
                    .disabled(controlsDisabled)
                    .onChange(of: dictation.localeIdentifier) { _, _ in
                        Task { await dictation.refresh() }
                    }

                    if let availability = dictation.availability, availability.status != .installed {
                        HStack(spacing: 8) {
                            Text(availability.status == .needsDownload
                                 ? "Download this speech language before recording."
                                 : "This speech language is not ready. Check Transcription Settings.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if availability.status == .needsDownload {
                                Button("Download") { dictation.downloadLanguage() }
                                    .controlSize(.small)
                                    .disabled(dictation.isWorking)
                            }
                        }
                    }
                } else if whisperSetup.choice == .whisper {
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
                        if !managedWhisper.downloadableModels.isEmpty {
                            Section("Available to Download") {
                                ForEach(managedWhisper.downloadableModels) { model in
                                    Text("\(model.title) (\(ByteCountFormatter.string(fromByteCount: model.byteCount, countStyle: .file)))")
                                        .tag(model.id)
                                }
                            }
                        }
                    }
                    .disabled(controlsDisabled || managedWhisper.isRefreshing)

                    WhisperLanguagePicker(selection: $whisperSetup.language)
                        .disabled(controlsDisabled)

                    if managedWhisper.isDownloading {
                        HStack(spacing: 8) {
                            ProgressView(value: managedWhisper.progress)
                                .frame(maxWidth: 160)
                            Text(managedWhisper.progress, format: .percent.precision(.fractionLength(0)))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("Cancel") { managedWhisper.cancelDownload() }
                                .controlSize(.small)
                        }
                    } else if managedWhisper.isRefreshing {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Checking Whisper model…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if !managedWhisper.isReady {
                        HStack(spacing: 8) {
                            Text("Download the selected model or switch to Apple Speech.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("Download Model") {
                                managedWhisper.downloadSelectedModel()
                            }
                            .controlSize(.small)
                        }
                    }
                    if let modelError = managedWhisper.errorMessage {
                        Text(modelError).font(.caption).foregroundStyle(.red)
                    }
                } else {
                    WhisperLanguagePicker(selection: $whisperSetup.language)
                        .disabled(controlsDisabled)

                    if !isDictationWhisperReady {
                        Text("Configure custom FFmpeg Whisper files and consent in Transcription Settings, or switch to Apple Speech above.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(10)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))

            HStack {
                if dictation.isRecording {
                    Label("Recording", systemImage: "mic.fill").foregroundStyle(.red)
                    Button("Stop and Transcribe") { dictation.stopAndTranscribe() }
                } else {
                    Button("Start Recording", systemImage: "mic") { dictation.start() }
                        .disabled(dictation.isWorking || managedWhisper.isDownloading
                            || (whisperSetup.choice == .appleSpeech && dictation.availability?.status != .installed)
                            || (whisperSetup.choice != .appleSpeech && !isDictationWhisperReady))
                }
                if dictation.isWorking { ProgressView().controlSize(.small) }
                if dictation.isRecording || dictation.isWorking {
                    Button("Cancel") { dictation.cancel() }
                }
            }

            if let message = dictation.errorMessage { Text(message).font(.caption).foregroundStyle(.red) }

            if !dictation.transcript.isEmpty {
                Text("Transcript — review and edit").font(.headline)
                TextEditor(text: $reviewedText).frame(minHeight: 110)
                    .accessibilityLabel("Dictation transcript")
                    .disabled(dictation.isWorking || dictation.isRecording)
            }
        }
    }
}
