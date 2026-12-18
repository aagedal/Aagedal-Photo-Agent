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
    let flaggedCount: Int

    init(
        completed: Int,
        total: Int,
        currentFilename: String,
        actionName: String,
        flaggedCount: Int = 0
    ) {
        self.completed = completed
        self.total = total
        self.currentFilename = currentFilename
        self.actionName = actionName
        self.flaggedCount = flaggedCount
    }

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(max(Double(completed) / Double(total), 0), 1)
    }
}

/// Outcome of running Auto Draft on one photo in a batch.
nonisolated struct AutoDevelopBatchItemResult: Sendable {
    let url: URL
    /// Persisted camera raw settings (nil when the photo solved to neutral and has no other edits).
    let persistedSettings: CameraRawSettings?
    /// Settings ready for in-memory `ImageFile` / thumbnail rendering (includes RAW as-shot WB).
    let inMemorySettings: CameraRawSettings?
    let diagnostics: AutoDevelopDiagnostics?
    let failureReason: String?
    let wasCancelled: Bool

    var succeeded: Bool {
        failureReason == nil && !wasCancelled
    }
}

/// Errors produced when decoding or persisting one photo in a batch Auto Draft run.
nonisolated enum AutoDevelopBatchError: LocalizedError, Equatable, Sendable {
    case iCloudDownloadPending
    case unsupportedFormat
    case decodeFailed
    case solverFailed
    case writeRefused(String)

    var errorDescription: String? {
        switch self {
        case .iCloudDownloadPending:
            return "Photo is still downloading from iCloud."
        case .unsupportedFormat:
            return "File format does not support Auto Draft."
        case .decodeFailed:
            return "Could not decode image for Auto Draft."
        case .solverFailed:
            return "Could not compute Auto Draft adjustments."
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
    typealias ExistingSettingsLoader = @Sendable (_ target: AutoDevelopBatchTarget) async -> CameraRawSettings?
    typealias SettingsPersister = @Sendable (
        _ url: URL,
        _ updatedSettings: CameraRawSettings?,
        _ options: AutoDevelopDraftOptions,
        _ usesIncrementalWhiteBalance: Bool
    ) async throws -> Void

    /// Bounded decode resolution for background analysis (solver renders 384px linear + 768px Vision).
    static let analysisMaxPixelSize: CGFloat = 1024

    private let draftService: AutoDevelopDraftService
    private let vlmAdvisor: AutoDevelopVLMAdvisor
    private let sourceLoader: SourceLoader
    private let existingSettingsLoader: ExistingSettingsLoader
    private let settingsPersister: SettingsPersister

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
                try await Self.defaultLoadSource(for: target)
            },
            existingSettingsLoader: { target in
                await Self.defaultLoadExistingSettings(
                    for: target,
                    metadataReadService: metadataReadService,
                    xmpSidecarService: xmpSidecarService
                )
            },
            settingsPersister: { url, updatedSettings, options, usesIncrementalWB in
                try await Self.defaultPersistSettings(
                    updatedSettings,
                    for: url,
                    options: options,
                    usesIncrementalWhiteBalance: usesIncrementalWB,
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

            let existing = await existingSettingsLoader(target)
            try Task.checkCancellation()

            let service = draftService
            let advisor = vlmAdvisor
            let draft = await Task.detached(priority: .utility) { () -> AutoDevelopDraftResult? in
                guard !Task.isCancelled else { return nil }
                return await service.generateDraftAsync(
                    for: loaded.ciImage,
                    context: loaded.context,
                    existingSettings: existing,
                    options: options,
                    vlmAdvisor: advisor
                )
            }.value

            try Task.checkCancellation()
            guard let draft else {
                throw AutoDevelopBatchError.solverFailed
            }

            let usesIncrementalWB = loaded.context.usesIncrementalWhiteBalance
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
                try await settingsPersister(target.url, merged, options, usesIncrementalWB)
            }

            var inMemory = merged
            if !usesIncrementalWB {
                inMemory?.asShotNeutralTemperature = loaded.context.asShotNeutralTemperature
                inMemory?.asShotNeutralTint = loaded.context.asShotNeutralTint
            }

            return AutoDevelopBatchItemResult(
                url: target.url,
                persistedSettings: merged,
                inMemorySettings: inMemory,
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

    private static func defaultLoadSource(for target: AutoDevelopBatchTarget) async throws -> LoadedSource {
        guard !target.isICloudDownloadPending else {
            throw AutoDevelopBatchError.iCloudDownloadPending
        }
        guard SupportedImageFormats.isSupported(url: target.url) else {
            throw AutoDevelopBatchError.unsupportedFormat
        }

        let targetOrientation = target.exifOrientation ?? FullScreenImageCache.fileEXIFOrientation(at: target.url)

        if SupportedImageFormats.isRaw(url: target.url) {
            guard let raw = await DevelopSourceDecodeService.shared.loadRAW(
                from: target.url,
                maxPixelSize: analysisMaxPixelSize,
                targetOrientation: targetOrientation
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
    ) async -> CameraRawSettings? {
        if let sidecar = xmpSidecarService.loadDevelopSettings(for: target.url), !sidecar.isEmpty {
            return sidecar
        }
        if target.developSettingsLoaded {
            return (target.existingCameraRaw?.isEmpty == false) ? target.existingCameraRaw : nil
        }
        if !SupportedImageFormats.isRaw(url: target.url) {
            if let embedded = try? await metadataReadService.readFullMetadata(url: target.url).cameraRaw,
               !embedded.isEmpty {
                return embedded
            }
        }
        return (target.existingCameraRaw?.isEmpty == false) ? target.existingCameraRaw : nil
    }

    private static func defaultPersistSettings(
        _ updatedSettings: CameraRawSettings?,
        for url: URL,
        options: AutoDevelopDraftOptions,
        usesIncrementalWhiteBalance: Bool,
        xmpSidecarService: XMPSidecarService,
        writeEngine: any MetadataWriteEngine,
        allowsCredentialedEmbed: Bool
    ) async throws {
        let isPairedJPEG = !SupportedImageFormats.isRaw(url: url)
            && PhotoSidecarOwnership.stemSidecarDevelopBelongsToRawSibling(of: url, requiringFreshListing: true)

        if !isPairedJPEG {
            try await xmpSidecarService.saveCameraRawOnlySerialized(
                updatedSettings,
                orientation: nil,
                for: url
            )
            return
        }

        // The JPEG half of a RAW+JPEG pair keeps its Develop settings embedded because the
        // shared stem `.xmp` sidecar's Camera Raw block belongs to the RAW sibling.
        let fields = pairedJPEGWriteFields(
            for: updatedSettings,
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
