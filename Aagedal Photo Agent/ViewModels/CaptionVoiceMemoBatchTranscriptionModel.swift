import Foundation
import Observation

/// Native consent owns one immutable photo/provider snapshot. The retained executor
/// owns persistence; dismissing a view never cancels or replaces admitted work.
@MainActor @Observable
final class CaptionVoiceMemoBatchTranscriptionModel {
    nonisolated struct Dependencies: Sendable {
        let prepare: @Sendable ([URL]) async throws -> AutomationVoiceTranscriptionBatchService.PreparedBatch
        let validateProvider: @Sendable (AutomationVoiceTranscriptionBatchService.Provider) async throws -> Void
        let hasExistingReview: @Sendable (URL) async throws -> Bool
        let submit: @Sendable (AutomationVoiceTranscriptionBatchService.PreparedBatch,
                               AutomationVoiceTranscriptionBatchService.Provider) async throws -> AutomationOperationRegistry.Record
        let inspect: @Sendable (UUID) async throws -> AutomationOperationRegistry.Record
        let wait: @Sendable (UUID) async throws -> AutomationOperationRegistry.Record
        let cancel: @Sendable (UUID) async throws -> AutomationOperationRegistry.Record
        var downloadLanguage: @Sendable (Locale) async throws -> Void = { _ in }

        static func live() -> Self {
            let worker = CaptionVoiceMemoBatchWorker()
            return Self(prepare: { try await worker.prepare($0) },
                        validateProvider: { try await worker.validateProvider($0) },
                        hasExistingReview: { try await worker.hasExistingReview($0) },
                        submit: { try await worker.submit($0, provider: $1) },
                        inspect: { try await worker.inspect($0) },
                        wait: { try await worker.wait($0) },
                        cancel: { try await worker.cancel($0) },
                        downloadLanguage: { try await worker.downloadLanguage($0) })
        }
    }

    nonisolated struct Snapshot: Sendable {
        let imageURLs: [URL]
        let providerTitle: String
        let languageTitle: String
        fileprivate let prepared: AutomationVoiceTranscriptionBatchService.PreparedBatch
        fileprivate let provider: AutomationVoiceTranscriptionBatchService.Provider
        var outputModeTitle: String? {
            guard case .whisper(let whisper) = provider else { return nil }
            return whisper.configurationSnapshot.translate ? String(localized: "Output: Translate into English") : String(localized: "Output: Original language")
        }
    }

    private(set) var selectedLanguageIdentifier = "auto"
    private(set) var availableLanguages: [WhisperTranscriptionLanguage.Option] = []
    private(set) var snapshot: Snapshot?
    private(set) var selectedImageURLs: [URL] = []
    private(set) var activeImageURLs: [URL] = []
    private(set) var activeProviderTitle: String?
    private(set) var activeLanguageTitle: String?
    private(set) var record: AutomationOperationRegistry.Record?
    private(set) var isChecking = false
    private(set) var isRunning = false
    private(set) var isRequestingCancellation = false
    private(set) var isResetting = false
    private(set) var errorMessage: String?
    private(set) var completionToken: UInt64 = 0
    /// The work stopped but its final record could not be read back.
    private(set) var statusUnconfirmed = false
    /// Preparation failed because the provider isn't set up (Whisper model, Apple language).
    private(set) var needsProviderSetup = false
    /// The Apple Speech language that must be downloaded before this batch can run.
    private(set) var missingAppleLanguage: Locale?
    private(set) var isDownloadingLanguage = false

    /// Consecutive failed completion waits before the batch stops waiting. The retained
    /// coordinator only throws once its task has exited, so retries cover transient history
    /// reads; a permanently unreadable operations file must not hold capacity forever.
    nonisolated static let maximumWaitAttempts = 8

    @ObservationIgnored private let dependencies: Dependencies
    @ObservationIgnored private let waitRetryDelay: @Sendable (Int) -> Duration
    @ObservationIgnored private let beginExecution: @MainActor () -> Bool
    @ObservationIgnored private let endExecution: @MainActor () -> Void
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var executionTask: Task<Void, Never>?
    @ObservationIgnored private var cancellationRequested = false
    @ObservationIgnored private var cancelledBeforeSubmission = false
    @ObservationIgnored private weak var activityHistory: ActivityHistoryStore?
    @ObservationIgnored private var activityID = UUID()

    init(dependencies: Dependencies? = nil, activityHistory: ActivityHistoryStore? = nil,
         beginExecution: @escaping @MainActor () -> Bool = { FFmpegWhisperSetupModel.shared.beginTranscription() },
         endExecution: @escaping @MainActor () -> Void = { FFmpegWhisperSetupModel.shared.finishTranscription() },
         waitRetryDelay: @escaping @Sendable (Int) -> Duration = { attempt in
             .milliseconds(min(300 << min(attempt, 4), 5_000))
         }) {
        self.dependencies = dependencies ?? UITestVoiceTranscriptionBatchFixture.currentDependenciesForModel() ?? .live()
        self.waitRetryDelay = waitRetryDelay
        self.activityHistory = activityHistory
        self.beginExecution = beginExecution
        self.endExecution = endExecution
    }

    var savedDraftImageURLs: [URL] {
        (record?.batchProgress?.items ?? []).compactMap { item in
            guard item.outcome == .draftSaved, activeImageURLs.indices.contains(item.index) else { return nil }
            return activeImageURLs[item.index]
        }
    }

    var statusMessage: String {
        let saved = savedDraftImageURLs.count
        let suffix = String(localized: "\(saved) of \(activeImageURLs.count) transcripts saved. Existing reviews are kept.")
        if isRequestingCancellation || (isRunning && cancellationRequested) {
            return String(localized: "Cancellation requested. Waiting for the current item to stop safely. \(suffix)")
        }
        if isRunning { return String(localized: "Transcribing the confirmed photos. \(suffix)") }
        if cancelledBeforeSubmission { return String(localized: "Batch cancelled before transcription started. No drafts were saved.") }
        if statusUnconfirmed {
            return String(localized: "Transcription stopped, but its final status could not be read. \(suffix) Check each photo's transcript in Caption before trying again.")
        }
        switch record?.outcome {
        case .verified: return String(localized: "\(suffix) Open a transcript in Caption to use it in metadata.")
        case .cancelled: return String(localized: "Batch cancelled. \(suffix) Saved drafts remain available; unfinished photos were not restarted.")
        case .recoveryRequired, .partialUncertain:
            return String(localized: "Batch stopped with an uncertain save. \(suffix) Check the affected photo before trying again.")
        case .failed, .stale: return String(localized: "Batch finished with failed or changed photos. \(suffix)")
        case nil:
            if !activeImageURLs.isEmpty, errorMessage != nil {
                return String(localized: "The batch didn't start and nothing was saved. Fix the issue shown, then prepare the batch again.")
            }
            return String(localized: "Confirm the Browser selection to transcribe its voice memos.")
        }
    }

    func resetTranscripts(imageURLs: [URL]) async -> Bool {
        guard !isRunning, !isChecking, !isResetting,
              (1...AutomationVoiceTranscriptionBatchService.maximumPhotos).contains(imageURLs.count) else { return false }
        isResetting = true
        snapshot = nil
        errorMessage = nil
        defer { isResetting = false }
        var failures: [String] = []
        for url in imageURLs {
            do {
                try await MetadataSidecarService().resetVoiceMemoTranscriptSerialized(for: url, in: url.deletingLastPathComponent())
            } catch { failures.append("\(url.lastPathComponent): \(error.localizedDescription)") }
        }
        if !failures.isEmpty {
            errorMessage = failures.joined(separator: "\n")
            return false
        }
        return true
    }

    func itemStatus(at index: Int) -> String {
        guard let item = record?.batchProgress?.items.first(where: { $0.index == index }) else {
            return isRunning ? String(localized: "Waiting to start") : String(localized: "Not started")
        }
        switch item.outcome {
        case .draftSaved: return String(localized: "Transcript saved")
        case .failed: return String(localized: "Failed · no transcript saved")
        case .stale: return String(localized: "Source changed · no transcript saved")
        case .cancelled: return String(localized: "Cancelled · no transcript saved")
        case .recoveryRequired: return String(localized: "Save uncertain · check transcript")
        case nil:
            return item.state == .running ? String(localized: "Transcribing") : String(localized: "Not started")
        }
    }

    func prepare(imageURLs: [URL], provider: AutomationVoiceTranscriptionBatchService.Provider?,
                 providerTitle: String, languageTitle: String,
                 languageIdentifier: String = "auto", availableLanguages: [WhisperTranscriptionLanguage.Option] = [],
                 reviewOrSaveBusy: Bool, providerBusy: Bool) async {
        guard !isRunning, !isChecking else { return }
        generation &+= 1
        let requested = generation
        selectedLanguageIdentifier = languageIdentifier
        self.availableLanguages = availableLanguages
        selectedImageURLs = imageURLs.map(\.standardizedFileURL)
        snapshot = nil
        errorMessage = nil
        needsProviderSetup = false
        missingAppleLanguage = nil
        guard !reviewOrSaveBusy, !providerBusy else {
            errorMessage = String(localized: "Finish the current review, save, or transcription before preparing a batch.")
            return
        }
        let urls = selectedImageURLs
        guard (1...AutomationVoiceTranscriptionBatchService.maximumPhotos).contains(urls.count),
              urls.allSatisfy({ $0.isFileURL && $0.path.hasPrefix("/") }),
              Set(urls).count == urls.count else {
            errorMessage = String(localized: "Select 1–8 different photos with separate voice-memo sidecars.")
            return
        }
        guard let provider else {
            errorMessage = String(localized: "The selected transcription provider is not ready. Complete its setup in Settings.")
            needsProviderSetup = true
            return
        }
        isChecking = true
        defer { if generation == requested { isChecking = false } }
        do {
            try await dependencies.validateProvider(provider)
        } catch {
            guard generation == requested, !(error is CancellationError) else { return }
            errorMessage = Self.message(for: error)
            needsProviderSetup = true
            if case .apple(let locale) = provider,
               (error as? VoiceMemoTranscriptionError) == .languageDownloadRequired {
                missingAppleLanguage = locale
            }
            return
        }
        do {
            let prepared = try await dependencies.prepare(urls)
            guard prepared.imageURLs == urls else { throw AutomationVoiceTranscriptionBatchService.Failure.invalidPhotos }
            for url in urls {
                if try await dependencies.hasExistingReview(url) { throw VoiceMemoTranscriptionError.existingTranscript }
            }
            try Task.checkCancellation()
            guard generation == requested else { return }
            snapshot = Snapshot(imageURLs: urls, providerTitle: providerTitle, languageTitle: languageTitle,
                                prepared: prepared, provider: provider)
        } catch {
            guard generation == requested else { return }
            if !(error is CancellationError) { errorMessage = Self.message(for: error) }
        }
    }

    /// Downloads the missing Apple Speech language; the caller prepares the batch again.
    func downloadMissingLanguage() async -> Bool {
        guard let locale = missingAppleLanguage, !isDownloadingLanguage, !isRunning else { return false }
        isDownloadingLanguage = true
        defer { isDownloadingLanguage = false }
        do {
            try await dependencies.downloadLanguage(locale)
            return true
        } catch is CancellationError {
            return false
        } catch {
            errorMessage = String(localized: "The language could not be downloaded. \(error.localizedDescription)")
            return false
        }
    }

    func dismissConfirmation() {
        guard !isRunning else { return }
        generation &+= 1
        snapshot = nil
        isChecking = false
    }

    /// The unstructured task deliberately survives SwiftUI task cancellation. Capacity
    /// remains held until the retained executor acknowledges a drained terminal result,
    /// or its wait has failed `maximumWaitAttempts` times in a row.
    func confirm(consent: Bool, reviewOrSaveBusy: Bool, providerBusy: Bool) async {
        guard start(consent: consent, reviewOrSaveBusy: reviewOrSaveBusy, providerBusy: providerBusy),
              let executionTask else { return }
        await executionTask.value
    }

    /// Starts retained work synchronously so the confirmation sheet can close immediately.
    @discardableResult
    func start(consent: Bool, reviewOrSaveBusy: Bool, providerBusy: Bool) -> Bool {
        guard consent, !isRunning, !isResetting, let snapshot else { return false }
        guard !reviewOrSaveBusy, !providerBusy, beginExecution() else {
            errorMessage = String(localized: "Finish the current review, save, or transcription before starting this batch.")
            return false
        }
        self.snapshot = nil
        activeImageURLs = snapshot.imageURLs
        activeProviderTitle = snapshot.providerTitle
        activeLanguageTitle = snapshot.languageTitle
        record = nil
        errorMessage = nil
        cancellationRequested = false
        cancelledBeforeSubmission = false
        statusUnconfirmed = false
        isRequestingCancellation = false
        isRunning = true
        activityID = UUID()
        let work = Task { [self] in await execute(snapshot) }
        executionTask = work
        return true
    }

    func requestCancellation() async {
        guard isRunning, !isRequestingCancellation else { return }
        cancellationRequested = true
        isRequestingCancellation = true
        guard let record, !record.isTerminal else { return }
        do { self.record = try await dependencies.cancel(record.id) }
        catch {
            isRequestingCancellation = false
            errorMessage = String(localized: "The cancellation request could not be saved. Transcription remains active. \(error.localizedDescription)")
        }
    }

    private func execute(_ snapshot: Snapshot) async {
        do {
            try await dependencies.validateProvider(snapshot.provider)
            for url in snapshot.imageURLs {
                if try await dependencies.hasExistingReview(url) { throw VoiceMemoTranscriptionError.existingTranscript }
            }
            if cancellationRequested {
                cancelledBeforeSubmission = true
                finishExecution()
                return
            }
            let admitted = try await dependencies.submit(snapshot.prepared, snapshot.provider)
            record = admitted
            let id = admitted.id
            if cancellationRequested {
                do { record = try await dependencies.cancel(id) }
                catch {
                    isRequestingCancellation = false
                    errorMessage = String(localized: "The cancellation request could not be saved. Transcription remains active. \(error.localizedDescription)")
                }
            }
            let polling = Task { [self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .milliseconds(200))
                        let current = try await dependencies.inspect(id)
                        guard !Task.isCancelled else { return }
                        record = current
                    } catch is CancellationError { return }
                    catch { /* The owning wait remains authoritative; never infer rollback. */ }
                }
            }
            // A transient wait/history failure does not claim completion: retain global
            // capacity and retry the owner's wait. Only after repeated failures, when the
            // retained task has exited, stop waiting without inventing an outcome.
            var failedWaits = 0
            while true {
                do {
                    let completed = try await dependencies.wait(id)
                    guard completed.isTerminal else { throw AutomationOperationRegistry.Failure.invalidTransition }
                    polling.cancel()
                    await polling.value
                    record = completed
                    errorMessage = nil
                    completionToken &+= 1
                    finishExecution()
                    return
                } catch {
                    failedWaits += 1
                    if failedWaits >= Self.maximumWaitAttempts {
                        polling.cancel()
                        await polling.value
                        if let current = try? await dependencies.inspect(id) { record = current }
                        statusUnconfirmed = record?.isTerminal != true
                        errorMessage = statusUnconfirmed
                            ? String(localized: "Batch status could not be read: \(error.localizedDescription)") : nil
                        completionToken &+= 1
                        finishExecution()
                        return
                    }
                    errorMessage = String(localized: "Batch status could not be confirmed. Waiting for transcription to finish safely. \(error.localizedDescription)")
                    try? await Task.sleep(for: waitRetryDelay(failedWaits))
                }
            }
        } catch {
            errorMessage = Self.message(for: error)
            finishExecution()
        }
    }

    private func finishExecution() {
        let files = activeImageURLs.enumerated().map { index, url in
            let saved = record?.batchProgress?.items.first(where: { $0.index == index })?.outcome == .draftSaved
            return ActivityFileRecord(fileName: url.lastPathComponent,
                destination: url.deletingLastPathComponent().path,
                succeeded: saved, verification: saved ? .verified : .notApplicable,
                statusDetail: itemStatus(at: index))
        }
        activityHistory?.record(ActivityEntry(id: activityID, kind: .transcription, date: .now,
            title: [activeProviderTitle, activeLanguageTitle].compactMap { $0 }.joined(separator: " · "),
            successCount: files.filter(\.succeeded).count, totalCount: files.count,
            wasCancelled: cancelledBeforeSubmission || record?.outcome == .cancelled, files: files))
        isRunning = false
        isRequestingCancellation = false
        executionTask = nil
        endExecution()
    }

    private static func message(for error: Error) -> String {
        if let failure = error as? AutomationVoiceTranscriptionBatchService.Failure {
            switch failure {
            case .invalidPhotos: return String(localized: "Select 1–8 different photos with supported WAV voice memos and separate sidecars.")
            case .sourceChanged: return String(localized: "A photo or voice memo changed after confirmation. Prepare the batch again.")
            case .invalidDraft: return String(localized: "The generated transcript could not be validated.")
            case .guardRefused: return String(localized: "Transcription authorization or input changed. Review the batch again.")
            case .cancelledBeforeSave: return String(localized: "Transcription was cancelled before saving this draft.")
            }
        }
        return error.localizedDescription
    }
}

/// Registry construction and synchronous filesystem transactions run on this actor's
/// utility executor. No native UI callback performs registry work on the main thread.
private actor CaptionVoiceMemoBatchWorker {
    nonisolated let filesystemQueue = DispatchSerialQueue(label: "com.aagedal.photo-agent.caption-transcription-batch", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { filesystemQueue.asUnownedSerialExecutor() }
    private var registry: AutomationOperationRegistry?
    private var service: AutomationVoiceTranscriptionBatchService?
    private let transcripts = VoiceMemoTranscriptionService()

    private func executor() throws -> AutomationVoiceTranscriptionBatchService {
        if let service { return service }
        let registry = AutomationOperationRegistry(storageDirectory: try AutomationOperationRegistry.defaultStorageDirectory())
        let service = AutomationVoiceTranscriptionBatchService(registry: registry)
        self.registry = registry
        self.service = service
        return service
    }

    func prepare(_ urls: [URL]) async throws -> AutomationVoiceTranscriptionBatchService.PreparedBatch {
        try await executor().prepare(imageURLs: urls)
    }
    func validateProvider(_ provider: AutomationVoiceTranscriptionBatchService.Provider) async throws {
        switch provider {
        case .apple(let locale):
            let availability = await transcripts.availability(preferredLocale: locale)
            guard let selected = availability.selectedLocale,
                  Self.localeKey(selected) == Self.localeKey(locale) else { throw VoiceMemoTranscriptionError.unsupportedLanguage }
            switch availability.status {
            case .installed: break
            case .unsupported: throw VoiceMemoTranscriptionError.unsupportedLanguage
            case .needsDownload, .downloading: throw VoiceMemoTranscriptionError.languageDownloadRequired
            case .reservationLimitReached:
                throw VoiceMemoTranscriptionError.languageReservationLimitReached(maximum: availability.maximumReservedLocales)
            }
        case .whisper(let provider): try await provider.validateReadiness()
        }
    }
    private nonisolated static func localeKey(_ locale: Locale) -> String {
        locale.identifier.replacingOccurrences(of: "_", with: "-").lowercased()
    }
    func downloadLanguage(_ locale: Locale) async throws {
        _ = try await transcripts.downloadLanguage(locale)
    }
    func hasExistingReview(_ url: URL) async throws -> Bool {
        try await transcripts.loadPersistedDraft(imageURL: url) != nil
    }
    func submit(_ prepared: AutomationVoiceTranscriptionBatchService.PreparedBatch,
                provider: AutomationVoiceTranscriptionBatchService.Provider) async throws -> AutomationOperationRegistry.Record {
        try await executor().submit(prepared: prepared, provider: provider)
    }
    func inspect(_ id: UUID) throws -> AutomationOperationRegistry.Record {
        guard let registry else { throw AutomationOperationRegistry.Failure.unknownOperation }
        return try registry.inspect(id)
    }
    func wait(_ id: UUID) async throws -> AutomationOperationRegistry.Record {
        try await executor().waitForCompletion(id)
    }
    func cancel(_ id: UUID) throws -> AutomationOperationRegistry.Record {
        guard let registry else { throw AutomationOperationRegistry.Failure.unknownOperation }
        return try registry.requestCancellation(id)
    }
}
