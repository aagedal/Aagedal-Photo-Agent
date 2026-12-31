import CoreImage
import Foundation
import os

private nonisolated let batchAutoDraftLog = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "com.aagedal.photo-agent",
    category: "AutoDevelopBatch"
)

/// Snapshot of one browser photo passed into a background Auto Draft batch.
nonisolated struct AutoDevelopBatchTarget: Equatable, Sendable {
    let url: URL
    /// Display EXIF orientation (1–8), or `nil` to read the file's EXIF orientation during decode.
    let exifOrientation: Int?
    let existingCameraRaw: CameraRawSettings?
    let developSettingsLoaded: Bool
    let isICloudDownloadPending: Bool

    init(
        url: URL,
        exifOrientation: Int? = nil,
        existingCameraRaw: CameraRawSettings? = nil,
        developSettingsLoaded: Bool = false,
        isICloudDownloadPending: Bool = false
    ) {
        self.url = url
        self.exifOrientation = exifOrientation
        self.existingCameraRaw = existingCameraRaw
        self.developSettingsLoaded = developSettingsLoaded
        self.isICloudDownloadPending = isICloudDownloadPending
    }
}

/// One queued item in a dynamic background Auto Draft queue.
nonisolated struct AutoDevelopBatchQueueItem: Equatable, Sendable {
    let target: AutoDevelopBatchTarget
    let options: AutoDevelopDraftOptions
}

/// Live progress reported by a running background Auto Draft batch.
nonisolated struct AutoDevelopBatchProgress: Equatable, Sendable {
    let completed: Int
    let total: Int
    let currentFilename: String
    let actionName: String

    init(
        completed: Int,
        total: Int,
        currentFilename: String,
        actionName: String
    ) {
        self.completed = completed
        self.total = total
        self.currentFilename = currentFilename
        self.actionName = actionName
    }

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(max(Double(completed) / Double(total), 0), 1)
    }
}

/// Post-write disk verification evidence so the live `MetadataViewModel` can advance its
/// conflict-detection baselines (`editorXMPWriteBaseline` / `primaryDevelopSourceBaseline`)
/// after an out-of-editor Auto Draft write.
nonisolated struct AutoDevelopBatchPersistenceResult: Sendable {
    let mergedSettings: CameraRawSettings?
    let xmpWriteSnapshot: XMPSidecarWriteSnapshot?
    let updatedXMPMetadata: IPTCMetadata?
    let sourceRevision: SourceImageRevision?
    let didWriteToSidecar: Bool
    let didWriteToImageFile: Bool
}

/// Outcome of running Auto Draft on one photo in a batch.
nonisolated struct AutoDevelopBatchItemResult: Sendable {
    let url: URL
    /// Persisted camera raw settings (nil when the photo solved to neutral and has no other edits).
    let persistedSettings: CameraRawSettings?
    /// Settings ready for in-memory `ImageFile` / thumbnail rendering (includes RAW as-shot WB).
    let inMemorySettings: CameraRawSettings?
    let persistenceResult: AutoDevelopBatchPersistenceResult?
    let diagnostics: AutoDevelopDiagnostics?
    let failureReason: String?
    let wasCancelled: Bool

    init(
        url: URL,
        persistedSettings: CameraRawSettings?,
        inMemorySettings: CameraRawSettings?,
        persistenceResult: AutoDevelopBatchPersistenceResult? = nil,
        diagnostics: AutoDevelopDiagnostics?,
        failureReason: String?,
        wasCancelled: Bool
    ) {
        self.url = url
        self.persistedSettings = persistedSettings
        self.inMemorySettings = inMemorySettings
        self.persistenceResult = persistenceResult
        self.diagnostics = diagnostics
        self.failureReason = failureReason
        self.wasCancelled = wasCancelled
    }

    var succeeded: Bool {
        failureReason == nil && !wasCancelled
    }
}

/// Errors produced when decoding or persisting one photo in a batch Auto Draft run.
nonisolated enum AutoDevelopBatchError: LocalizedError, Equatable, Sendable {
    case iCloudDownloadPending
    case unsupportedFormat
    case fileMissing
    case decodeFailed
    case solverFailed
    case writeRefused(String)

    var errorDescription: String? {
        switch self {
        case .iCloudDownloadPending:
            return String(localized: "Photo is still downloading from iCloud.")
        case .unsupportedFormat:
            return String(localized: "File format does not support Auto Draft.")
        case .fileMissing:
            return String(localized: "Photo is no longer at its original location.")
        case .decodeFailed:
            return String(localized: "Could not decode image for Auto Draft.")
        case .solverFailed:
            return String(localized: "Could not compute Auto Draft adjustments.")
        case .writeRefused(let message):
            return message
        }
    }
}

/// Headless, cancellable background batch runner for Auto Draft.
///
/// Decodes one bounded preview at a time off the main actor (reusing `DevelopSourceDecodeService`
/// so RAW demosaics share the app's single serialized queue and never spike memory), merges the
/// solved stages onto each photo's existing `CameraRawSettings` without losing crop/masks/curves,
/// and persists safely to the `.xmp` sidecar (or embedded develop fields for paired RAW+JPEG
/// JPEGs, obeying Content Credentials refusal rules).
nonisolated struct AutoDevelopBatchService: Sendable {
    struct LoadedSource: @unchecked Sendable {
        let ciImage: CIImage
        let context: AutoDevelopSourceContext
    }

    typealias SourceLoader = @Sendable (_ target: AutoDevelopBatchTarget) async throws -> LoadedSource
    typealias ExistingSettingsLoader = @Sendable (_ target: AutoDevelopBatchTarget) async throws -> CameraRawSettings?
    typealias SettingsPersister = @Sendable (
        _ url: URL,
        _ updatedSettings: CameraRawSettings?,
        _ options: AutoDevelopDraftOptions,
        _ usesIncrementalWhiteBalance: Bool
    ) async throws -> Void
    typealias AtomicDraftPersister = @Sendable (
        _ url: URL,
        _ draft: AutoDevelopDraftResult,
        _ options: AutoDevelopDraftOptions,
        _ usesIncrementalWhiteBalance: Bool
    ) async throws -> AutoDevelopBatchPersistenceResult

    /// Bounded decode resolution for background analysis (solver renders 384px linear + 1280px Vision).
    static let analysisMaxPixelSize: CGFloat = 1280

    private let draftService: AutoDevelopDraftService
    private let vlmAdvisor: AutoDevelopVLMAdvisor
    private let sourceLoader: SourceLoader
    private let existingSettingsLoader: ExistingSettingsLoader
    private let settingsPersister: SettingsPersister?
    private let atomicPersister: AtomicDraftPersister?

    init(
        draftService: AutoDevelopDraftService = AutoDevelopDraftService(),
        vlmAdvisor: AutoDevelopVLMAdvisor = .disabled,
        sourceLoader: @escaping SourceLoader,
        existingSettingsLoader: @escaping ExistingSettingsLoader,
        settingsPersister: @escaping SettingsPersister
    ) {
        self.draftService = draftService
        self.vlmAdvisor = vlmAdvisor
        self.sourceLoader = sourceLoader
        self.existingSettingsLoader = existingSettingsLoader
        self.settingsPersister = settingsPersister
        self.atomicPersister = nil
    }

    init(
        draftService: AutoDevelopDraftService = AutoDevelopDraftService(),
        vlmAdvisor: AutoDevelopVLMAdvisor = .disabled,
        sourceLoader: @escaping SourceLoader,
        existingSettingsLoader: @escaping ExistingSettingsLoader,
        atomicPersister: @escaping AtomicDraftPersister
    ) {
        self.draftService = draftService
        self.vlmAdvisor = vlmAdvisor
        self.sourceLoader = sourceLoader
        self.existingSettingsLoader = existingSettingsLoader
        self.settingsPersister = nil
        self.atomicPersister = atomicPersister
    }

    /// Production batch runner wired to the app's decode, metadata read, XMP sidecar, write, and optional VLM services.
    static func live(
        metadataReadService: SwiftExifReadService,
        writeEngine: any MetadataWriteEngine,
        xmpSidecarService: XMPSidecarService = XMPSidecarService(),
        allowsCredentialedEmbed: Bool = false,
        vlmBackend: DescriptionAssistantBackend? = nil
    ) -> AutoDevelopBatchService {
        AutoDevelopBatchService(
            draftService: AutoDevelopDraftService(),
            vlmAdvisor: AutoDevelopVLMAdvisor.live(backend: vlmBackend),
            sourceLoader: { target in
                try await Self.defaultLoadSource(for: target, xmpSidecarService: xmpSidecarService)
            },
            existingSettingsLoader: { target in
                try await Self.defaultLoadExistingSettings(
                    for: target,
                    metadataReadService: metadataReadService,
                    xmpSidecarService: xmpSidecarService
                )
            },
            atomicPersister: { url, draft, options, usesIncrementalWB in
                try await Self.defaultPersistAtomically(
                    draft: draft,
                    for: url,
                    options: options,
                    usesIncrementalWhiteBalance: usesIncrementalWB,
                    metadataReadService: metadataReadService,
                    xmpSidecarService: xmpSidecarService,
                    writeEngine: writeEngine,
                    allowsCredentialedEmbed: allowsCredentialedEmbed
                )
            }
        )
    }

    /// Processes a single photo end-to-end: decode → solve → merge → persist.
    func process(
        _ target: AutoDevelopBatchTarget,
        options: AutoDevelopDraftOptions = .all
    ) async -> AutoDevelopBatchItemResult {
        if Task.isCancelled {
            return AutoDevelopBatchItemResult(
                url: target.url,
                persistedSettings: nil,
                inMemorySettings: nil,
                diagnostics: nil,
                failureReason: nil,
                wasCancelled: true
            )
        }

        do {
            let loaded = try await sourceLoader(target)
            try Task.checkCancellation()

            let existing = try await existingSettingsLoader(target)
            try Task.checkCancellation()

            let service = draftService
            let advisor = vlmAdvisor
            let draftTask = Task.detached(priority: .utility) { () -> AutoDevelopDraftResult? in
                guard !Task.isCancelled else { return nil }
                return await service.generateDraftAsync(
                    for: loaded.ciImage,
                    context: loaded.context,
                    existingSettings: existing,
                    options: options,
                    vlmAdvisor: advisor
                )
            }
            let draft = await withTaskCancellationHandler {
                await draftTask.value
            } onCancel: {
                draftTask.cancel()
            }

            try Task.checkCancellation()
            guard let draft else {
                throw AutoDevelopBatchError.solverFailed
            }

            let usesIncrementalWB = loaded.context.usesIncrementalWhiteBalance
            let persistedSettings: CameraRawSettings?
            let persistenceResult: AutoDevelopBatchPersistenceResult?

            if let atomicPersister {
                let outcome = try await atomicPersister(target.url, draft, options, usesIncrementalWB)
                persistedSettings = outcome.mergedSettings
                persistenceResult = outcome
            } else {
                let merged = DevelopSettingsMutation.applying({ cameraRaw in
                    cameraRaw = draft.applying(
                        to: cameraRaw,
                        options: options,
                        usesIncrementalWhiteBalance: usesIncrementalWB
                    )
                }, to: existing)

                try Task.checkCancellation()

                // Avoid creating an empty sidecar if both existing and solved settings are neutral.
                if merged != nil || existing != nil {
                    try await settingsPersister?(target.url, merged, options, usesIncrementalWB)
                }
                persistedSettings = merged
                persistenceResult = nil
            }

            var inMemory = persistedSettings
            if !usesIncrementalWB {
                inMemory?.asShotNeutralTemperature = loaded.context.asShotNeutralTemperature
                inMemory?.asShotNeutralTint = loaded.context.asShotNeutralTint
            }

            return AutoDevelopBatchItemResult(
                url: target.url,
                persistedSettings: persistedSettings,
                inMemorySettings: inMemory,
                persistenceResult: persistenceResult,
                diagnostics: draft.diagnostics,
                failureReason: nil,
                wasCancelled: false
            )
        } catch is CancellationError {
            return AutoDevelopBatchItemResult(
                url: target.url,
                persistedSettings: nil,
                inMemorySettings: nil,
                diagnostics: nil,
                failureReason: nil,
                wasCancelled: true
            )
        } catch {
            batchAutoDraftLog.error(
                "Auto Draft failed for \(target.url.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription)"
            )
            return AutoDevelopBatchItemResult(
                url: target.url,
                persistedSettings: nil,
                inMemorySettings: nil,
                diagnostics: nil,
                failureReason: error.localizedDescription,
                wasCancelled: false
            )
        }
    }

    /// Runs Auto Draft sequentially across `targets`, invoking callbacks as each photo starts and finishes.
    func run(
        targets: [AutoDevelopBatchTarget],
        options: AutoDevelopDraftOptions = .all,
        onStartPhoto: (@Sendable (_ index: Int, _ target: AutoDevelopBatchTarget) async -> Void)? = nil,
        onPhotoCompleted: (@Sendable (_ index: Int, _ result: AutoDevelopBatchItemResult) async -> Void)? = nil
    ) async -> [AutoDevelopBatchItemResult] {
        var results: [AutoDevelopBatchItemResult] = []
        results.reserveCapacity(targets.count)

        for (index, target) in targets.enumerated() {
            if Task.isCancelled { break }
            if let onStartPhoto {
                await onStartPhoto(index, target)
            }
            if Task.isCancelled { break }

            let outcome = await process(target, options: options)
            if outcome.wasCancelled { break }

            results.append(outcome)
            if let onPhotoCompleted {
                await onPhotoCompleted(index, outcome)
            }
        }

        return results
    }

    /// Processes items dynamically from an appendable queue until `nextItem()` returns `nil` or cancelled.
    /// Allows users to right-click and add more photos while a batch is already running.
    func runQueue(
        nextItem: @Sendable () async -> AutoDevelopBatchQueueItem?,
        onPhotoCompleted: (@Sendable (_ item: AutoDevelopBatchQueueItem, _ result: AutoDevelopBatchItemResult) async -> Void)? = nil
    ) async -> [AutoDevelopBatchItemResult] {
        var results: [AutoDevelopBatchItemResult] = []
        while !Task.isCancelled {
            guard let item = await nextItem() else { break }
            if Task.isCancelled { break }
            let outcome = await process(item.target, options: item.options)
            if outcome.wasCancelled { break }
            results.append(outcome)
            if let onPhotoCompleted {
                await onPhotoCompleted(item, outcome)
            }
        }
        return results
    }

    // MARK: - Default Production Stages

    static func resolvedRAWDecodeProfile(
        for target: AutoDevelopBatchTarget,
        xmpSidecarService: XMPSidecarService
    ) -> RAWDecodeProfile? {
        if let profile = target.existingCameraRaw?.rawDecodeProfile {
            return profile
        }
        guard !target.developSettingsLoaded else { return nil }
        return xmpSidecarService.loadDevelopSettings(for: target.url)?.rawDecodeProfile
    }

    private static func defaultLoadSource(
        for target: AutoDevelopBatchTarget,
        xmpSidecarService: XMPSidecarService = XMPSidecarService()
    ) async throws -> LoadedSource {
        guard !target.isICloudDownloadPending else {
            throw AutoDevelopBatchError.iCloudDownloadPending
        }
        guard SupportedImageFormats.isSupported(url: target.url) else {
            throw AutoDevelopBatchError.unsupportedFormat
        }

        let targetOrientation = target.exifOrientation ?? FullScreenImageCache.fileEXIFOrientation(at: target.url)

        if SupportedImageFormats.isRaw(url: target.url) {
            let decodeProfile = resolvedRAWDecodeProfile(
                for: target,
                xmpSidecarService: xmpSidecarService
            )
            guard let raw = await DevelopSourceDecodeService.shared.loadRAW(
                from: target.url,
                maxPixelSize: analysisMaxPixelSize,
                targetOrientation: targetOrientation,
                decodeProfile: decodeProfile
            ) else {
                throw AutoDevelopBatchError.decodeFailed
            }
            let context = AutoDevelopSourceContext(
                usesIncrementalWhiteBalance: false,
                asShotNeutralTemperature: Double(raw.neutralTemperature),
                asShotNeutralTint: Double(raw.neutralTint),
                sourceHasHDRHeadroom: true,
                exifOrientation: targetOrientation
            )
            return LoadedSource(ciImage: raw.image, context: context)
        } else {
            guard let source = await DevelopSourceDecodeService.shared.loadNonRAWPreview(
                from: target.url,
                maxPixelSize: analysisMaxPixelSize,
                targetOrientation: targetOrientation
            ), let ciImage = source.ciImage else {
                throw AutoDevelopBatchError.decodeFailed
            }
            let context = AutoDevelopSourceContext(
                usesIncrementalWhiteBalance: true,
                asShotNeutralTemperature: 6_500,
                asShotNeutralTint: 0,
                sourceHasHDRHeadroom: false,
                exifOrientation: targetOrientation
            )
            return LoadedSource(ciImage: ciImage, context: context)
        }
    }

    private static func defaultLoadExistingSettings(
        for target: AutoDevelopBatchTarget,
        metadataReadService: SwiftExifReadService,
        xmpSidecarService: XMPSidecarService
    ) async throws -> CameraRawSettings? {
        guard FileManager.default.fileExists(atPath: target.url.path) else {
            throw AutoDevelopBatchError.fileMissing
        }
        let isPairedJPEG = !SupportedImageFormats.isRaw(url: target.url)
            && PhotoSidecarOwnership.stemSidecarDevelopBelongsToRawSibling(of: target.url, requiringFreshListing: true)
        if !isPairedJPEG,
           let sidecar = xmpSidecarService.loadDevelopSettings(for: target.url),
           !sidecar.isEmpty {
            return sidecar
        }
        if !SupportedImageFormats.isRaw(url: target.url) {
            // Propagate read errors rather than swallowing them with `try?` so existing embedded
            // crops, masks, or Anonymizer redactions can never be silently dropped.
            let embedded = try await metadataReadService.readFullMetadata(url: target.url).cameraRaw
            if let embedded, !embedded.isEmpty {
                return embedded
            }
            return nil
        }
        return nil
    }

    private static func defaultPersistAtomically(
        draft: AutoDevelopDraftResult,
        for url: URL,
        options: AutoDevelopDraftOptions,
        usesIncrementalWhiteBalance: Bool,
        metadataReadService: SwiftExifReadService,
        xmpSidecarService: XMPSidecarService,
        writeEngine: any MetadataWriteEngine,
        allowsCredentialedEmbed: Bool
    ) async throws -> AutoDevelopBatchPersistenceResult {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw AutoDevelopBatchError.fileMissing
        }
        let isRaw = SupportedImageFormats.isRaw(url: url)
        let isPairedJPEG = !isRaw
            && PhotoSidecarOwnership.stemSidecarDevelopBelongsToRawSibling(of: url, requiringFreshListing: true)

        if !isPairedJPEG {
            let outcome: (
                merged: CameraRawSettings?,
                hadExistingWithoutSidecar: Bool,
                wroteSidecar: Bool,
                snapshot: XMPSidecarWriteSnapshot?,
                parsedXMP: IPTCMetadata?
            )
            do {
                outcome = try await xmpSidecarService.updateCameraRawAtomicallySerialized(
                    for: url,
                    fallbackExisting: {
                        guard !isRaw else { return nil }
                        // Caller already holds `MetadataIOCoordinator` lock for `url`; read directly
                        // without re-acquiring the non-reentrant per-URL lock.
                        let embedded = try metadataReadService.readFullMetadataHoldingLock(url: url).cameraRaw
                        return (embedded?.isEmpty == false) ? embedded : nil
                    },
                    mutation: { latestExisting in
                        DevelopSettingsMutation.applying({ cameraRaw in
                            cameraRaw = draft.applying(
                                to: cameraRaw,
                                options: options,
                                usesIncrementalWhiteBalance: usesIncrementalWhiteBalance
                            )
                        }, to: latestExisting)
                    }
                )
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                throw AutoDevelopBatchError.fileMissing
            }

            // If a standalone non-RAW file had embedded `crs:` edits (no sidecar) and Auto Draft
            // solved to neutral, clear those embedded `crs:` stages so reload matches in-memory state.
            if outcome.hadExistingWithoutSidecar && outcome.merged == nil && !outcome.wroteSidecar {
                let fields = pairedJPEGWriteFields(
                    for: nil,
                    options: options,
                    usesIncrementalWhiteBalance: usesIncrementalWhiteBalance
                )
                let report = try await writeEngine.writeDevelopFields(
                    fields,
                    to: [url],
                    structuredData: StructuredWriteData(),
                    allowsCredentialedEmbed: allowsCredentialedEmbed
                )
                if let message = report.message {
                    throw AutoDevelopBatchError.writeRefused(message)
                }
                let updatedRevision = try? await SourceImageRevision.capture(at: url)
                return AutoDevelopBatchPersistenceResult(
                    mergedSettings: nil,
                    xmpWriteSnapshot: nil,
                    updatedXMPMetadata: nil,
                    sourceRevision: updatedRevision,
                    didWriteToSidecar: false,
                    didWriteToImageFile: true
                )
            }

            return AutoDevelopBatchPersistenceResult(
                mergedSettings: outcome.merged,
                xmpWriteSnapshot: outcome.snapshot,
                updatedXMPMetadata: outcome.parsedXMP,
                sourceRevision: nil,
                didWriteToSidecar: outcome.wroteSidecar,
                didWriteToImageFile: false
            )
        }

        // The JPEG half of a RAW+JPEG pair keeps its Develop settings embedded because the
        // shared stem `.xmp` sidecar's Camera Raw block belongs to the RAW sibling.
        let latestEmbedded = try await metadataReadService.readFullMetadata(url: url).cameraRaw
        let merged = DevelopSettingsMutation.applying({ cameraRaw in
            cameraRaw = draft.applying(
                to: cameraRaw,
                options: options,
                usesIncrementalWhiteBalance: usesIncrementalWhiteBalance
            )
        }, to: (latestEmbedded?.isEmpty == false) ? latestEmbedded : nil)

        if merged == nil && (latestEmbedded?.isEmpty != false) {
            return AutoDevelopBatchPersistenceResult(
                mergedSettings: nil,
                xmpWriteSnapshot: nil,
                updatedXMPMetadata: nil,
                sourceRevision: nil,
                didWriteToSidecar: false,
                didWriteToImageFile: false
            )
        }

        let fields = pairedJPEGWriteFields(
            for: merged,
            options: options,
            usesIncrementalWhiteBalance: usesIncrementalWhiteBalance
        )
        let report = try await writeEngine.writeDevelopFields(
            fields,
            to: [url],
            structuredData: StructuredWriteData(),
            allowsCredentialedEmbed: allowsCredentialedEmbed
        )
        if let message = report.message {
            throw AutoDevelopBatchError.writeRefused(message)
        }
        let updatedRevision = try? await SourceImageRevision.capture(at: url)
        return AutoDevelopBatchPersistenceResult(
            mergedSettings: merged,
            xmpWriteSnapshot: nil,
            updatedXMPMetadata: nil,
            sourceRevision: updatedRevision,
            didWriteToSidecar: false,
            didWriteToImageFile: true
        )
    }

    /// Emits only the scalar `crs:` fields owned by the enabled Auto Draft stages so an embedded
    /// write on a paired RAW+JPEG file never disturbs existing crops, masks, tone curves, or HSL.
    static func pairedJPEGWriteFields(
        for settings: CameraRawSettings?,
        options: AutoDevelopDraftOptions,
        usesIncrementalWhiteBalance: Bool
    ) -> [MetadataFieldKey: String] {
        func signedInt(_ value: Int) -> String { value > 0 ? "+\(value)" : "\(value)" }
        func signedDouble(_ value: Double, precision: Int) -> String {
            let absValue = String(format: "%.\(precision)f", abs(value))
            if value > 0 { return "+\(absValue)" }
            if value < 0 { return "-\(absValue)" }
            return absValue
        }

        var fields: [MetadataFieldKey: String] = [:]
        fields[.crsVersion] = settings?.version ?? "15.4"
        fields[.crsProcessVersion] = settings?.processVersion ?? "15.4"
        let hasSettings = settings.map { $0.hasSettings ?? !$0.isEmpty } ?? false
        fields[.crsHasSettings] = hasSettings ? "True" : "False"

        if options.adjustWhiteBalance {
            fields[.crsWhiteBalance] = settings?.whiteBalance ?? ""
            if usesIncrementalWhiteBalance {
                fields[.crsIncrementalTemperature] = settings?.incrementalTemperature.map(signedInt) ?? ""
                fields[.crsIncrementalTint] = settings?.incrementalTint.map(signedInt) ?? ""
                fields[.crsTemperature] = ""
                fields[.crsTint] = ""
            } else {
                fields[.crsTemperature] = settings?.temperature.map(String.init) ?? ""
                fields[.crsTint] = settings?.tint.map(signedInt) ?? ""
                fields[.crsIncrementalTemperature] = ""
                fields[.crsIncrementalTint] = ""
            }
        }
        if options.adjustTone {
            fields[.crsExposure2012] = settings?.exposure2012.map { signedDouble($0, precision: 2) } ?? ""
            fields[.crsContrast2012] = settings?.contrast2012.map(signedInt) ?? ""
            fields[.crsHighlights2012] = settings?.highlights2012.map(signedInt) ?? ""
            fields[.crsShadows2012] = settings?.shadows2012.map(signedInt) ?? ""
            fields[.crsWhites2012] = settings?.whites2012.map(signedInt) ?? ""
            fields[.crsBlacks2012] = settings?.blacks2012.map(signedInt) ?? ""
        }
        if options.adjustColor {
            fields[.crsSaturation] = settings?.saturation.map(signedInt) ?? ""
        }
        return fields
    }
}
