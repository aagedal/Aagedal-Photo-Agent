import Foundation
import Observation

nonisolated enum VoiceMemoTranscriptionProviderChoice: String, CaseIterable, Sendable {
    case appleSpeech, whisper, customWhisper
    var title: String {
        switch self {
        case .appleSpeech: return "Apple Speech"
        case .whisper: return "Whisper"
        case .customWhisper: return String(localized: "Custom FFmpeg Whisper")
        }
    }
}

@MainActor @Observable
final class FFmpegWhisperSetupModel {
    /// Consent and admitted identities are shared by Settings and Caption until app quit or revocation.
    static let shared = FFmpegWhisperSetupModel()
    private(set) var isTranscribing = false

    func beginTranscription() -> Bool {
        guard !isTranscribing else { return false }
        isTranscribing = true
        return true
    }

    func finishTranscription() { isTranscribing = false }

    /// A Caption transcription that keeps running after its photo was left. It still holds the
    /// shared lock above, so Caption shows it (with Cancel) wherever the lock blocks new work.
    struct DetachedTranscription: Equatable {
        let id: UUID
        let imageURL: URL
    }
    private(set) var detachedTranscription: DetachedTranscription?
    /// Failure of a detached transcription, kept until dismissed because its panel is gone.
    private(set) var detachedTranscriptionFailure: String?
    @ObservationIgnored private var cancelDetached: (() -> Void)?
    @ObservationIgnored private var detachedCancelRequested = false

    func recordDetachedTranscription(imageURL: URL, cancel: @escaping () -> Void) -> UUID {
        let job = DetachedTranscription(id: UUID(), imageURL: imageURL.standardizedFileURL)
        detachedTranscription = job
        detachedTranscriptionFailure = nil
        cancelDetached = cancel
        detachedCancelRequested = false
        return job.id
    }

    func finishDetachedTranscription(id: UUID, failure: String?) {
        guard let job = detachedTranscription, job.id == id else { return }
        detachedTranscription = nil
        cancelDetached = nil
        if let failure, !detachedCancelRequested {
            detachedTranscriptionFailure = String(localized: "Transcribing \(job.imageURL.lastPathComponent) failed: \(failure)")
        }
        detachedCancelRequested = false
    }

    func cancelDetachedTranscription() {
        detachedCancelRequested = true
        cancelDetached?()
    }

    func dismissDetachedTranscriptionFailure() {
        detachedTranscriptionFailure = nil
    }

    static let preferenceKey = "voiceMemo.transcriptionProvider"
    static let appleSpeechLocaleKey = "voiceMemo.appleSpeech.localeIdentifier"
    static let executableBookmarkKey = "voiceMemo.whisper.executableBookmark"
    static let modelBookmarkKey = "voiceMemo.whisper.modelBookmark"
    static let languageKey = "voiceMemo.whisper.language"
    static let translateKey = "voiceMemo.whisper.translate"
    static let useGPUKey = "voiceMemo.whisper.useGPU"
    static let useVADKey = "voiceMemo.whisper.useVAD"
    var appleSpeechLocaleIdentifier: String {
        didSet {
            let trimmed = appleSpeechLocaleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != appleSpeechLocaleIdentifier { appleSpeechLocaleIdentifier = trimmed }
            if !trimmed.isEmpty {
                defaults.set(trimmed, forKey: Self.appleSpeechLocaleKey)
            }
        }
    }
    var language: String {
        didSet {
            let normalized = String(language.prefix(16)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalized != language { language = normalized }
            if isLanguageValid { defaults.set(language, forKey: Self.languageKey) }
        }
    }
    var translate: Bool {
        didSet { defaults.set(translate, forKey: Self.translateKey) }
    }
    var useGPU: Bool {
        didSet { defaults.set(useGPU, forKey: Self.useGPUKey) }
    }
    var useVAD: Bool {
        didSet { defaults.set(useVAD, forKey: Self.useVADKey) }
    }
    var isLanguageValid: Bool { Self.isValidLanguage(language) }

    private static func isValidLanguage(_ language: String) -> Bool {
        WhisperTranscriptionLanguage.isValid(language)
    }

    var choice: VoiceMemoTranscriptionProviderChoice {
        didSet { defaults.set(choice.rawValue, forKey: Self.preferenceKey) }
    }
    private(set) var executableURL: URL?
    private(set) var modelURL: URL?
    private(set) var isPreparing = false
    private(set) var errorMessage: String?
    private(set) var isReady = false
    var executionConsent = false {
        didSet { if !executionConsent { invalidate() } }
    }
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let bookmarks: FFmpegWhisperBookmarkService
    @ObservationIgnored private var executableRequest = UUID()
    @ObservationIgnored private var modelRequest = UUID()
    @ObservationIgnored private let admission: FFmpegWhisperArtifactAdmissionService
    @ObservationIgnored private var executableAccess: WhisperArtifactAccess?
    @ObservationIgnored private var modelAccess: WhisperArtifactAccess?
    @ObservationIgnored private var receipt: FFmpegWhisperArtifactAdmissionService.Receipt?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()

    static let sessionDefaults: UserDefaults = {
        let configuration = UITestLaunchConfiguration.current
        guard configuration.isEnabled else { return AppDefaults.store }
        let identifier = configuration.whisperDefaultsSuite ?? UUID().uuidString
        return UserDefaults(suiteName: "com.aagedal.photo-agent.ui-tests.whisper.\(identifier)")!
    }()

    init(defaults: UserDefaults? = nil,
         admission: FFmpegWhisperArtifactAdmissionService = FFmpegWhisperArtifactAdmissionService(),
         bookmarks: FFmpegWhisperBookmarkService = FFmpegWhisperBookmarkService()) {
        let defaults = defaults ?? Self.sessionDefaults
        self.defaults = defaults
        self.admission = admission
        self.bookmarks = bookmarks
        let savedAppleLocale = defaults.string(forKey: Self.appleSpeechLocaleKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        appleSpeechLocaleIdentifier = (savedAppleLocale?.isEmpty == false)
            ? savedAppleLocale!
            : Locale.current.identifier
        let savedLanguage = defaults.string(forKey: Self.languageKey) ?? "auto"
        language = Self.isValidLanguage(savedLanguage) ? savedLanguage : "auto"
        translate = defaults.bool(forKey: Self.translateKey)
        useGPU = defaults.object(forKey: Self.useGPUKey) == nil ? true : defaults.bool(forKey: Self.useGPUKey)
        useVAD = defaults.object(forKey: Self.useVADKey) == nil ? true : defaults.bool(forKey: Self.useVADKey)
        choice = defaults.string(forKey: Self.preferenceKey)
            .flatMap(VoiceMemoTranscriptionProviderChoice.init(rawValue:)) ?? .appleSpeech
    }

    func restoreSelections() async {
        let executableRequest = executableRequest
        let modelRequest = modelRequest
        await restore(executable: true, request: executableRequest)
        await restore(executable: false, request: modelRequest)
    }

    private func restore(executable: Bool, request: UUID) async {
        let key = executable ? Self.executableBookmarkKey : Self.modelBookmarkKey
        guard !Task.isCancelled, request == (executable ? executableRequest : modelRequest),
              (executable ? executableURL : modelURL) == nil,
              let data = defaults.data(forKey: key) else { return }
        do {
            let selection = try await bookmarks.restore(data)
            guard !Task.isCancelled, request == (executable ? executableRequest : modelRequest) else { return }
            publish(selection, executable: executable)
        } catch {
            guard !Task.isCancelled, request == (executable ? executableRequest : modelRequest) else { return }
            // Keep recovery evidence until the user reselects or explicitly clears the files.
            errorMessage = String(localized: "A custom FFmpeg or Whisper model file can't be found. Reconnect its disk or choose the file again.")
        }
    }

    func select(_ url: URL, executable: Bool) async {
        // A file panel can outlive the enabled Settings form while Caption starts work.
        guard !isTranscribing else {
            errorMessage = String(localized: "Stop the transcription in Caption before changing these files.")
            return
        }
        invalidate()
        executionConsent = false
        let request = UUID()
        if executable {
            executableRequest = request
            executableAccess = nil
            executableURL = nil
        } else {
            modelRequest = request
            modelAccess = nil
            modelURL = nil
        }
        defaults.removeObject(forKey: executable ? Self.executableBookmarkKey : Self.modelBookmarkKey)
        errorMessage = nil
        do {
            let selection = try await bookmarks.select(url)
            guard !Task.isCancelled, request == (executable ? executableRequest : modelRequest) else { return }
            publish(selection, executable: executable)
        } catch {
            guard !Task.isCancelled, request == (executable ? executableRequest : modelRequest) else { return }
            errorMessage = String(localized: "Photo Agent couldn't keep access to this file. Choose a file on this Mac that you can open.")
        }
    }

    private func publish(_ selection: FFmpegWhisperBookmarkService.Selection, executable: Bool) {
        if executable {
            executableAccess = selection.access
            executableURL = selection.access.url
        } else {
            modelAccess = selection.access
            modelURL = selection.access.url
        }
        defaults.set(selection.bookmark, forKey: executable ? Self.executableBookmarkKey : Self.modelBookmarkKey)
    }

    func prepare() async {
        guard !Task.isCancelled, executionConsent, let executableAccess, let modelAccess, !isPreparing else { return }
        invalidate()
        let requested = generation
        isPreparing = true
        errorMessage = nil
        let work = Task { [admission] in
            do {
                let value = try await admission.admitCustom(
                    executableURL: executableAccess.url, modelURL: modelAccess.url)
                guard !Task.isCancelled, self.generation == requested else {
                    await admission.revoke(value)
                    if self.generation == requested { self.isPreparing = false }
                    return
                }
                self.receipt = value
                self.isReady = true
                self.isPreparing = false
            } catch {
                guard self.generation == requested else { return }
                self.isPreparing = false
                if !(error is CancellationError) {
                    self.errorMessage = String(localized: "These files can't be used. Choose the files themselves rather than aliases, make sure they aren't empty, and that the FFmpeg file is a program that can be run.")
                }
            }
        }
        task = work
        await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    func provider(language selectedLanguage: String? = nil, run: @escaping FFmpegWhisperTranscriptionProvider.Run = {
        try await FFmpegWhisperJobRunner().run($0)
    }) -> FFmpegWhisperTranscriptionProvider? {
        guard executionConsent, isReady, WhisperTranscriptionLanguage.isValid(selectedLanguage ?? language), let receipt, let executableAccess, let modelAccess else { return nil }
        let authorize = admission.authorizer(for: receipt)
        return FFmpegWhisperTranscriptionProvider(configuration: receipt.configuration(language: selectedLanguage ?? language, useGPU: useGPU, translate: translate),
            authorizeArtifacts: { configuration in
                // Strong captures keep sandbox grants alive until the provider's run completes.
                _ = executableAccess.url
                _ = modelAccess.url
                try await authorize(configuration)
            }, run: run)
    }

    func reportPickerError(_ error: Error) {
        if (error as? CocoaError)?.code != .userCancelled { errorMessage = error.localizedDescription }
    }

    func cancelPreparation() { invalidate() }

    func clear() {
        defaults.removeObject(forKey: Self.executableBookmarkKey)
        defaults.removeObject(forKey: Self.modelBookmarkKey)
        endSession()
    }

    func endSession() {
        executableRequest = UUID()
        modelRequest = UUID()
        invalidate()
        executionConsent = false
        executableAccess = nil
        modelAccess = nil
        executableURL = nil
        modelURL = nil
        errorMessage = nil
    }

    private func invalidate() {
        task?.cancel()
        task = nil
        generation = UUID()
        isPreparing = false
        isReady = false
        if let receipt {
            self.receipt = nil
            Task { [admission] in await admission.revoke(receipt) }
        }
    }
}
