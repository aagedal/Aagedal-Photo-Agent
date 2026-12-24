import Foundation
import os

/// Explicit per-field patch state for selective multi-image Develop edits:
/// `.unchanged` preserves each target photo's existing value; `.set(value)` overwrites it
/// (including `.set(nil)` when the user explicitly resets a slider).
nonisolated enum GlobalFieldPatch<Value: Equatable & Sendable>: Equatable, Sendable {
    case unchanged
    case set(Value)

    var isChanged: Bool {
        if case .set = self { return true }
        return false
    }

    mutating func merge(_ other: Self) {
        if case .set(let value) = other {
            self = .set(value)
        }
    }

    func apply(to target: inout Value) {
        if case .set(let value) = self {
            target = value
        }
    }
}

/// Per-property HSL channel patch so adjusting e.g. Red Saturation preserves every other
/// channel and Red Hue/Luminance on each selected photo.
nonisolated struct HSLChannelPatch: Equatable, Sendable {
    var saturation: GlobalFieldPatch<Int?> = .unchanged
    var luminance: GlobalFieldPatch<Int?> = .unchanged
    var hueShift: GlobalFieldPatch<Int?> = .unchanged

    var isEmpty: Bool {
        !saturation.isChanged && !luminance.isChanged && !hueShift.isChanged
    }

    mutating func merge(_ other: Self) {
        saturation.merge(other.saturation)
        luminance.merge(other.luminance)
        hueShift.merge(other.hueShift)
    }

    static func diff(from before: HSLColorAdjustment?, to after: HSLColorAdjustment?) -> Self {
        var patch = Self()
        if before?.saturation != after?.saturation { patch.saturation = .set(after?.saturation) }
        if before?.luminance != after?.luminance { patch.luminance = .set(after?.luminance) }
        if before?.hueShift != after?.hueShift { patch.hueShift = .set(after?.hueShift) }
        return patch
    }

    func apply(to target: inout HSLColorAdjustment?) {
        guard !isEmpty else { return }
        var channel = target ?? HSLColorAdjustment()
        saturation.apply(to: &channel.saturation)
        luminance.apply(to: &channel.luminance)
        hueShift.apply(to: &channel.hueShift)
        target = channel.isEmpty ? nil : channel
    }
}

/// Per-property Film Emulation patch so dragging e.g. Film Grain preserves each photo's
/// Vignette, Halation, Bloom, and Edge Blur.
nonisolated struct FilmEmulationPatch: Equatable, Sendable {
    var grain: GlobalFieldPatch<Double?> = .unchanged
    var grainCoarseness: GlobalFieldPatch<Double?> = .unchanged
    var halation: GlobalFieldPatch<Double?> = .unchanged
    var bloom: GlobalFieldPatch<Double?> = .unchanged
    var vignette: GlobalFieldPatch<Double?> = .unchanged
    var edgeBlur: GlobalFieldPatch<Double?> = .unchanged

    var isEmpty: Bool {
        !grain.isChanged && !grainCoarseness.isChanged && !halation.isChanged
            && !bloom.isChanged && !vignette.isChanged && !edgeBlur.isChanged
    }

    mutating func merge(_ other: Self) {
        grain.merge(other.grain)
        grainCoarseness.merge(other.grainCoarseness)
        halation.merge(other.halation)
        bloom.merge(other.bloom)
        vignette.merge(other.vignette)
        edgeBlur.merge(other.edgeBlur)
    }

    static func diff(from before: FilmEmulationSettings?, to after: FilmEmulationSettings?) -> Self {
        var patch = Self()
        if before?.grain != after?.grain { patch.grain = .set(after?.grain) }
        if before?.grainCoarseness != after?.grainCoarseness { patch.grainCoarseness = .set(after?.grainCoarseness) }
        if before?.halation != after?.halation { patch.halation = .set(after?.halation) }
        if before?.bloom != after?.bloom { patch.bloom = .set(after?.bloom) }
        if before?.vignette != after?.vignette { patch.vignette = .set(after?.vignette) }
        if before?.edgeBlur != after?.edgeBlur { patch.edgeBlur = .set(after?.edgeBlur) }
        return patch
    }

    func apply(to target: inout FilmEmulationSettings?) {
        guard !isEmpty else { return }
        var film = target ?? FilmEmulationSettings()
        grain.apply(to: &film.grain)
        grainCoarseness.apply(to: &film.grainCoarseness)
        halation.apply(to: &film.halation)
        bloom.apply(to: &film.bloom)
        vignette.apply(to: &film.vignette)
        edgeBlur.apply(to: &film.edgeBlur)
        target = film.isEmpty ? nil : film
    }
}

/// Captures only the Global-layer fields modified during a multi-image Develop gesture so
/// applying it across all selected photos updates only touched sliders while preserving each
/// photo's untouched global settings, local masks, watermarks, crops, and layer order.
nonisolated struct DevelopMultiSelectGlobalPatch: Equatable, Sendable {
    var resetsGlobalLayer: Bool = false
    var resetsWhiteBalance: Bool = false

    // White Balance
    var whiteBalance: GlobalFieldPatch<String?> = .unchanged
    var temperature: GlobalFieldPatch<Int?> = .unchanged
    var tint: GlobalFieldPatch<Int?> = .unchanged
    var incrementalTemperature: GlobalFieldPatch<Int?> = .unchanged
    var incrementalTint: GlobalFieldPatch<Int?> = .unchanged

    // Exposure / Tone
    var exposure2012: GlobalFieldPatch<Double?> = .unchanged
    var contrast2012: GlobalFieldPatch<Int?> = .unchanged
    var highlights2012: GlobalFieldPatch<Int?> = .unchanged
    var shadows2012: GlobalFieldPatch<Int?> = .unchanged
    var whites2012: GlobalFieldPatch<Int?> = .unchanged
    var blacks2012: GlobalFieldPatch<Int?> = .unchanged
    var highlightReconstruction: GlobalFieldPatch<Int?> = .unchanged
    var rawDecodeProfile: GlobalFieldPatch<RAWDecodeProfile?> = .unchanged

    // Color
    var saturation: GlobalFieldPatch<Int?> = .unchanged
    var vibrance: GlobalFieldPatch<Int?> = .unchanged
    var globalDensity: GlobalFieldPatch<Int?> = .unchanged

    // Detail
    var sharpness: GlobalFieldPatch<Int?> = .unchanged
    var clarity2012: GlobalFieldPatch<Int?> = .unchanged
    var dehaze: GlobalFieldPatch<Int?> = .unchanged

    // HDR / SDR
    var hdrEditMode: GlobalFieldPatch<Int?> = .unchanged
    var hdrMaxValue: GlobalFieldPatch<String?> = .unchanged
    var sdrBrightness: GlobalFieldPatch<Int?> = .unchanged
    var sdrContrast: GlobalFieldPatch<Int?> = .unchanged
    var sdrClarity: GlobalFieldPatch<Int?> = .unchanged
    var sdrHighlights: GlobalFieldPatch<Int?> = .unchanged
    var sdrShadows: GlobalFieldPatch<Int?> = .unchanged
    var sdrWhites: GlobalFieldPatch<Int?> = .unchanged
    var sdrBlend: GlobalFieldPatch<Int?> = .unchanged

    // Tone Curve
    var toneCurve: GlobalFieldPatch<ToneCurve?> = .unchanged

    // HSL (per-channel, per-property)
    var resetsAllHSL: Bool = false
    var hslRed = HSLChannelPatch()
    var hslYellow = HSLChannelPatch()
    var hslGreen = HSLChannelPatch()
    var hslCyan = HSLChannelPatch()
    var hslBlue = HSLChannelPatch()
    var hslMagenta = HSLChannelPatch()
    var hslSkinTone = HSLChannelPatch()

    // Film Emulation (per-property)
    var filmEmulation = FilmEmulationPatch()

    // Anonymizer
    var anonymizer: GlobalFieldPatch<AnonymizerSettings?> = .unchanged

    static var globalReset: Self {
        var patch = Self()
        patch.resetsGlobalLayer = true
        return patch
    }

    static var resetColor: Self {
        var patch = Self()
        patch.resetsWhiteBalance = true
        patch.saturation = .set(nil)
        patch.vibrance = .set(nil)
        patch.globalDensity = .set(nil)
        return patch
    }

    static var resetExposure: Self {
        var patch = Self()
        patch.exposure2012 = .set(nil)
        patch.contrast2012 = .set(nil)
        patch.highlights2012 = .set(nil)
        patch.shadows2012 = .set(nil)
        patch.whites2012 = .set(nil)
        patch.blacks2012 = .set(nil)
        patch.highlightReconstruction = .set(nil)
        return patch
    }

    static var resetDetail: Self {
        var patch = Self()
        patch.sharpness = .set(nil)
        patch.clarity2012 = .set(nil)
        patch.dehaze = .set(nil)
        return patch
    }

    static var resetHSL: Self {
        var patch = Self()
        patch.resetsAllHSL = true
        return patch
    }

    static var resetAnonymizer: Self {
        var patch = Self()
        patch.anonymizer = .set(nil)
        return patch
    }

    static var resetFilm: Self {
        var patch = Self()
        patch.filmEmulation = FilmEmulationPatch(
            grain: .set(nil),
            grainCoarseness: .set(nil),
            halation: .set(nil),
            bloom: .set(nil),
            vignette: .set(nil),
            edgeBlur: .set(nil)
        )
        return patch
    }

    var isEmpty: Bool {
        !resetsGlobalLayer
            && !resetsWhiteBalance
            && !whiteBalance.isChanged && !temperature.isChanged && !tint.isChanged
            && !incrementalTemperature.isChanged && !incrementalTint.isChanged
            && !exposure2012.isChanged && !contrast2012.isChanged
            && !highlights2012.isChanged && !shadows2012.isChanged
            && !whites2012.isChanged && !blacks2012.isChanged
            && !highlightReconstruction.isChanged && !rawDecodeProfile.isChanged
            && !saturation.isChanged && !vibrance.isChanged && !globalDensity.isChanged
            && !sharpness.isChanged && !clarity2012.isChanged && !dehaze.isChanged
            && !hdrEditMode.isChanged && !hdrMaxValue.isChanged
            && !sdrBrightness.isChanged && !sdrContrast.isChanged && !sdrClarity.isChanged
            && !sdrHighlights.isChanged && !sdrShadows.isChanged
            && !sdrWhites.isChanged && !sdrBlend.isChanged
            && !toneCurve.isChanged
            && !resetsAllHSL
            && hslRed.isEmpty && hslYellow.isEmpty && hslGreen.isEmpty
            && hslCyan.isEmpty && hslBlue.isEmpty && hslMagenta.isEmpty && hslSkinTone.isEmpty
            && filmEmulation.isEmpty
            && !anonymizer.isChanged
    }

    mutating func merge(_ other: Self) {
        if other.resetsGlobalLayer {
            self = other
            return
        }
        if other.resetsWhiteBalance {
            resetsWhiteBalance = true
            whiteBalance = .unchanged
            temperature = .unchanged
            tint = .unchanged
            incrementalTemperature = .unchanged
            incrementalTint = .unchanged
        } else if other.temperature.isChanged || other.tint.isChanged
                    || other.incrementalTemperature.isChanged || other.incrementalTint.isChanged {
            resetsWhiteBalance = false
        }
        whiteBalance.merge(other.whiteBalance)
        temperature.merge(other.temperature)
        tint.merge(other.tint)
        incrementalTemperature.merge(other.incrementalTemperature)
        incrementalTint.merge(other.incrementalTint)
        exposure2012.merge(other.exposure2012)
        contrast2012.merge(other.contrast2012)
        highlights2012.merge(other.highlights2012)
        shadows2012.merge(other.shadows2012)
        whites2012.merge(other.whites2012)
        blacks2012.merge(other.blacks2012)
        highlightReconstruction.merge(other.highlightReconstruction)
        rawDecodeProfile.merge(other.rawDecodeProfile)
        saturation.merge(other.saturation)
        vibrance.merge(other.vibrance)
        globalDensity.merge(other.globalDensity)
        sharpness.merge(other.sharpness)
        clarity2012.merge(other.clarity2012)
        dehaze.merge(other.dehaze)
        hdrEditMode.merge(other.hdrEditMode)
        hdrMaxValue.merge(other.hdrMaxValue)
        sdrBrightness.merge(other.sdrBrightness)
        sdrContrast.merge(other.sdrContrast)
        sdrClarity.merge(other.sdrClarity)
        sdrHighlights.merge(other.sdrHighlights)
        sdrShadows.merge(other.sdrShadows)
        sdrWhites.merge(other.sdrWhites)
        sdrBlend.merge(other.sdrBlend)
        toneCurve.merge(other.toneCurve)
        if other.resetsAllHSL {
            resetsAllHSL = true
            hslRed = HSLChannelPatch()
            hslYellow = HSLChannelPatch()
            hslGreen = HSLChannelPatch()
            hslCyan = HSLChannelPatch()
            hslBlue = HSLChannelPatch()
            hslMagenta = HSLChannelPatch()
            hslSkinTone = HSLChannelPatch()
        } else {
            hslRed.merge(other.hslRed)
            hslYellow.merge(other.hslYellow)
            hslGreen.merge(other.hslGreen)
            hslCyan.merge(other.hslCyan)
            hslBlue.merge(other.hslBlue)
            hslMagenta.merge(other.hslMagenta)
            hslSkinTone.merge(other.hslSkinTone)
        }
        filmEmulation.merge(other.filmEmulation)
        anonymizer.merge(other.anonymizer)
    }

    static func diff(from before: CameraRawSettings?, to after: CameraRawSettings?) -> Self {
        let lhs = before ?? CameraRawSettings()
        let rhs = after ?? CameraRawSettings()
        var patch = Self()

        if lhs.whiteBalance != rhs.whiteBalance { patch.whiteBalance = .set(rhs.whiteBalance) }
        if lhs.temperature != rhs.temperature { patch.temperature = .set(rhs.temperature) }
        if lhs.tint != rhs.tint { patch.tint = .set(rhs.tint) }
        if lhs.incrementalTemperature != rhs.incrementalTemperature {
            patch.incrementalTemperature = .set(rhs.incrementalTemperature)
        }
        if lhs.incrementalTint != rhs.incrementalTint {
            patch.incrementalTint = .set(rhs.incrementalTint)
        }
        if lhs.exposure2012 != rhs.exposure2012 { patch.exposure2012 = .set(rhs.exposure2012) }
        if lhs.contrast2012 != rhs.contrast2012 { patch.contrast2012 = .set(rhs.contrast2012) }
        if lhs.highlights2012 != rhs.highlights2012 { patch.highlights2012 = .set(rhs.highlights2012) }
        if lhs.shadows2012 != rhs.shadows2012 { patch.shadows2012 = .set(rhs.shadows2012) }
        if lhs.whites2012 != rhs.whites2012 { patch.whites2012 = .set(rhs.whites2012) }
        if lhs.blacks2012 != rhs.blacks2012 { patch.blacks2012 = .set(rhs.blacks2012) }
        if lhs.highlightReconstruction != rhs.highlightReconstruction {
            patch.highlightReconstruction = .set(rhs.highlightReconstruction)
        }
        if lhs.rawDecodeProfile != rhs.rawDecodeProfile {
            patch.rawDecodeProfile = .set(rhs.rawDecodeProfile)
        }
        if lhs.saturation != rhs.saturation { patch.saturation = .set(rhs.saturation) }
        if lhs.vibrance != rhs.vibrance { patch.vibrance = .set(rhs.vibrance) }
        if lhs.globalDensity != rhs.globalDensity { patch.globalDensity = .set(rhs.globalDensity) }
        if lhs.sharpness != rhs.sharpness { patch.sharpness = .set(rhs.sharpness) }
        if lhs.clarity2012 != rhs.clarity2012 { patch.clarity2012 = .set(rhs.clarity2012) }
        if lhs.dehaze != rhs.dehaze { patch.dehaze = .set(rhs.dehaze) }
        if lhs.hdrEditMode != rhs.hdrEditMode { patch.hdrEditMode = .set(rhs.hdrEditMode) }
        if lhs.hdrMaxValue != rhs.hdrMaxValue { patch.hdrMaxValue = .set(rhs.hdrMaxValue) }
        if lhs.sdrBrightness != rhs.sdrBrightness { patch.sdrBrightness = .set(rhs.sdrBrightness) }
        if lhs.sdrContrast != rhs.sdrContrast { patch.sdrContrast = .set(rhs.sdrContrast) }
        if lhs.sdrClarity != rhs.sdrClarity { patch.sdrClarity = .set(rhs.sdrClarity) }
        if lhs.sdrHighlights != rhs.sdrHighlights { patch.sdrHighlights = .set(rhs.sdrHighlights) }
        if lhs.sdrShadows != rhs.sdrShadows { patch.sdrShadows = .set(rhs.sdrShadows) }
        if lhs.sdrWhites != rhs.sdrWhites { patch.sdrWhites = .set(rhs.sdrWhites) }
        if lhs.sdrBlend != rhs.sdrBlend { patch.sdrBlend = .set(rhs.sdrBlend) }
        if lhs.toneCurve != rhs.toneCurve { patch.toneCurve = .set(rhs.toneCurve) }

        if lhs.hslAdjustments != rhs.hslAdjustments {
            patch.hslRed = HSLChannelPatch.diff(from: lhs.hslAdjustments?.red, to: rhs.hslAdjustments?.red)
            patch.hslYellow = HSLChannelPatch.diff(from: lhs.hslAdjustments?.yellow, to: rhs.hslAdjustments?.yellow)
            patch.hslGreen = HSLChannelPatch.diff(from: lhs.hslAdjustments?.green, to: rhs.hslAdjustments?.green)
            patch.hslCyan = HSLChannelPatch.diff(from: lhs.hslAdjustments?.cyan, to: rhs.hslAdjustments?.cyan)
            patch.hslBlue = HSLChannelPatch.diff(from: lhs.hslAdjustments?.blue, to: rhs.hslAdjustments?.blue)
            patch.hslMagenta = HSLChannelPatch.diff(from: lhs.hslAdjustments?.magenta, to: rhs.hslAdjustments?.magenta)
            patch.hslSkinTone = HSLChannelPatch.diff(from: lhs.hslAdjustments?.skinTone, to: rhs.hslAdjustments?.skinTone)
        }

        patch.filmEmulation = FilmEmulationPatch.diff(from: lhs.filmEmulation, to: rhs.filmEmulation)
        if lhs.anonymizer != rhs.anonymizer { patch.anonymizer = .set(rhs.anonymizer) }

        return patch
    }

    /// Applies only the touched Global-layer fields onto `target`, keeping every untouched
    /// global field, local mask, watermark, crop, layer order, and preserved ACR node intact.
    func applying(to target: CameraRawSettings?, isRaw: Bool) -> CameraRawSettings? {
        guard !isEmpty else { return target }
        return DevelopSettingsMutation.applying({ settings in
            if resetsGlobalLayer {
                GlobalLayerResetBehavior.reset(&settings, isRaw: isRaw)
            }

            // White balance: respect RAW (absolute Kelvin/tint) vs non-RAW (incremental) models
            // so a mixed RAW + JPEG multi-selection never writes incompatible WB fields.
            let isExplicitFullWBReset: Bool = resetsWhiteBalance || {
                guard case .set(let wb) = whiteBalance, (wb == nil || wb == "As Shot") else {
                    return false
                }
                let clearedRawBoth = temperature == .set(nil) && tint == .set(nil)
                let clearedIncBoth = incrementalTemperature == .set(nil) && incrementalTint == .set(nil)
                return clearedRawBoth || clearedIncBoth
            }()
            if isExplicitFullWBReset {
                settings.whiteBalance = isRaw ? "As Shot" : nil
                settings.temperature = nil
                settings.tint = nil
                settings.incrementalTemperature = nil
                settings.incrementalTint = nil
            } else if isRaw {
                if temperature.isChanged || tint.isChanged {
                    temperature.apply(to: &settings.temperature)
                    tint.apply(to: &settings.tint)
                    if settings.temperature != nil || settings.tint != nil {
                        settings.whiteBalance = "Custom"
                    } else if settings.whiteBalance == "Custom" {
                        settings.whiteBalance = "As Shot"
                    }
                }
            } else {
                if incrementalTemperature.isChanged || incrementalTint.isChanged {
                    incrementalTemperature.apply(to: &settings.incrementalTemperature)
                    incrementalTint.apply(to: &settings.incrementalTint)
                    if settings.incrementalTemperature != nil || settings.incrementalTint != nil {
                        settings.whiteBalance = "Custom"
                    } else if settings.whiteBalance == "Custom" {
                        settings.whiteBalance = nil
                    }
                }
            }

            exposure2012.apply(to: &settings.exposure2012)
            contrast2012.apply(to: &settings.contrast2012)
            highlights2012.apply(to: &settings.highlights2012)
            shadows2012.apply(to: &settings.shadows2012)
            whites2012.apply(to: &settings.whites2012)
            blacks2012.apply(to: &settings.blacks2012)
            highlightReconstruction.apply(to: &settings.highlightReconstruction)
            if isRaw {
                rawDecodeProfile.apply(to: &settings.rawDecodeProfile)
            }
            saturation.apply(to: &settings.saturation)
            vibrance.apply(to: &settings.vibrance)
            globalDensity.apply(to: &settings.globalDensity)
            sharpness.apply(to: &settings.sharpness)
            clarity2012.apply(to: &settings.clarity2012)
            dehaze.apply(to: &settings.dehaze)
            hdrEditMode.apply(to: &settings.hdrEditMode)
            hdrMaxValue.apply(to: &settings.hdrMaxValue)
            sdrBrightness.apply(to: &settings.sdrBrightness)
            sdrContrast.apply(to: &settings.sdrContrast)
            sdrClarity.apply(to: &settings.sdrClarity)
            sdrHighlights.apply(to: &settings.sdrHighlights)
            sdrShadows.apply(to: &settings.sdrShadows)
            sdrWhites.apply(to: &settings.sdrWhites)
            sdrBlend.apply(to: &settings.sdrBlend)
            toneCurve.apply(to: &settings.toneCurve)

            if resetsAllHSL {
                settings.hslAdjustments = nil
            }
            if !hslRed.isEmpty || !hslYellow.isEmpty || !hslGreen.isEmpty
                || !hslCyan.isEmpty || !hslBlue.isEmpty || !hslMagenta.isEmpty
                || !hslSkinTone.isEmpty {
                var hsl = settings.hslAdjustments ?? HSLAdjustments()
                hslRed.apply(to: &hsl.red)
                hslYellow.apply(to: &hsl.yellow)
                hslGreen.apply(to: &hsl.green)
                hslCyan.apply(to: &hsl.cyan)
                hslBlue.apply(to: &hsl.blue)
                hslMagenta.apply(to: &hsl.magenta)
                hslSkinTone.apply(to: &hsl.skinTone)
                settings.hslAdjustments = hsl.isEmpty ? nil : hsl
            }

            filmEmulation.apply(to: &settings.filmEmulation)
            anonymizer.apply(to: &settings.anonymizer)
        }, to: target)
    }
}

/// Outcome of persisting a multi-image Global-layer edit or undo/redo restoration.
nonisolated struct DevelopMultiSelectPersistenceOutcome: Sendable {
    var beforeByURL: [URL: CameraRawSettings?] = [:]
    var mergedByURL: [URL: CameraRawSettings?] = [:]
    var failures: [URL: String] = [:]
}

/// Mutable snapshot holder shared between an optimistic multi-select edit and its Undo/Redo
/// closures. Once atomic disk writes finish, `beforeByURL` and `afterByURL` are refined with the
/// true on-disk pre/post settings so undoing even previously-unloaded photos stays lossless.
@MainActor
final class DevelopMultiSelectUndoSnapshots {
    var beforeByURL: [URL: CameraRawSettings?]
    var afterByURL: [URL: CameraRawSettings?]

    init(
        beforeByURL: [URL: CameraRawSettings?],
        afterByURL: [URL: CameraRawSettings?]
    ) {
        self.beforeByURL = beforeByURL
        self.afterByURL = afterByURL
    }
}

/// Persists multi-image Global-layer mutations atomically per file, preserving each photo's
/// untouched disk edits, local masks, watermarks, crops, and RAW+JPEG ownership rules.
nonisolated enum DevelopMultiSelectGlobalPersistence {
    @concurrent
    static func loadEffectiveSettings(
        for url: URL,
        readService: SwiftExifReadService
    ) async -> CameraRawSettings? {
        let isRaw = SupportedImageFormats.isRaw(url: url)
        let isPairedJPEG = !isRaw
            && PhotoSidecarOwnership.stemSidecarDevelopBelongsToRawSibling(of: url, requiringFreshListing: true)
        let sidecarService = XMPSidecarService()

        if !isPairedJPEG,
           let sidecarSettings = sidecarService.loadSidecar(for: url)?.cameraRaw,
           !sidecarSettings.isEmpty {
            return sidecarSettings
        }
        guard !isRaw else { return nil }
        let embedded = try? await readService.readFullMetadata(url: url).cameraRaw
        return (embedded?.isEmpty == false) ? embedded : nil
    }

    @concurrent
    static func persistPatch(
        _ patch: DevelopMultiSelectGlobalPatch,
        to urls: [URL],
        readService: SwiftExifReadService,
        writeEngine: any MetadataWriteEngine,
        allowsCredentialedEmbed: Bool
    ) async -> DevelopMultiSelectPersistenceOutcome {
        await persist(
            urls: urls,
            readService: readService,
            writeEngine: writeEngine,
            allowsCredentialedEmbed: allowsCredentialedEmbed
        ) { latestExisting, isRaw in
            patch.applying(to: latestExisting, isRaw: isRaw)
        }
    }

    @concurrent
    static func persistSnapshots(
        _ snapshots: [(url: URL, settings: CameraRawSettings?)],
        readService: SwiftExifReadService,
        writeEngine: any MetadataWriteEngine,
        allowsCredentialedEmbed: Bool
    ) async -> DevelopMultiSelectPersistenceOutcome {
        let lookup = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.url, $0.settings) })
        let urls = snapshots.map(\.url)
        return await persist(
            urls: urls,
            readService: readService,
            writeEngine: writeEngine,
            allowsCredentialedEmbed: allowsCredentialedEmbed,
            mutationForURL: { url, _, _ in
                lookup[url] ?? nil
            }
        )
    }

    @concurrent
    private static func persist(
        urls: [URL],
        readService: SwiftExifReadService,
        writeEngine: any MetadataWriteEngine,
        allowsCredentialedEmbed: Bool,
        mutation: @escaping @Sendable (CameraRawSettings?, Bool) -> CameraRawSettings?
    ) async -> DevelopMultiSelectPersistenceOutcome {
        await persist(
            urls: urls,
            readService: readService,
            writeEngine: writeEngine,
            allowsCredentialedEmbed: allowsCredentialedEmbed,
            mutationForURL: { _, existing, isRaw in
                mutation(existing, isRaw)
            }
        )
    }

    @concurrent
    private static func persist(
        urls: [URL],
        readService: SwiftExifReadService,
        writeEngine: any MetadataWriteEngine,
        allowsCredentialedEmbed: Bool,
        mutationForURL: @escaping @Sendable (URL, CameraRawSettings?, Bool) -> CameraRawSettings?
    ) async -> DevelopMultiSelectPersistenceOutcome {
        let sidecarService = XMPSidecarService()
        var outcome = DevelopMultiSelectPersistenceOutcome()

        for url in urls {
            let isRaw = SupportedImageFormats.isRaw(url: url)
            let isPairedJPEG = !isRaw
                && PhotoSidecarOwnership.stemSidecarDevelopBelongsToRawSibling(of: url, requiringFreshListing: true)

            do {
                if !isPairedJPEG {
                    let capturedBefore = OSAllocatedUnfairLock<CameraRawSettings?>(initialState: nil)
                    let result = try await sidecarService.updateCameraRawAtomicallySerialized(
                        for: url,
                        fallbackExisting: {
                            guard !isRaw else { return nil }
                            let embedded = try readService.readFullMetadataHoldingLock(url: url).cameraRaw
                            return (embedded?.isEmpty == false) ? embedded : nil
                        },
                        mutation: { latestExisting in
                            capturedBefore.withLock { $0 = latestExisting }
                            return mutationForURL(url, latestExisting, isRaw)
                        }
                    )
                    // If a standalone non-RAW file carried embedded `crs:` with no sidecar and
                    // was cleared to neutral, clear embedded `crs:` so reload matches in-memory state.
                    if !isRaw, result.hadExistingWithoutSidecar, result.merged == nil, !result.wroteSidecar {
                        let report = try await writeEngine.writeDevelopFields(
                            CameraRawSettings().developWriteFields(),
                            to: [url],
                            structuredData: StructuredWriteData(replaceCameraRawBlock: true),
                            allowsCredentialedEmbed: allowsCredentialedEmbed
                        )
                        if let message = report.message {
                            outcome.failures[url] = message
                            continue
                        }
                    }
                    outcome.beforeByURL[url] = capturedBefore.withLock { $0 }
                    outcome.mergedByURL[url] = result.merged
                } else {
                    let latestEmbedded = try await readService.readFullMetadata(url: url).cameraRaw
                    let base = (latestEmbedded?.isEmpty == false) ? latestEmbedded : nil
                    let merged = mutationForURL(url, base, false)
                    let fields = (merged ?? CameraRawSettings()).developWriteFields()
                    let structured = StructuredWriteData(
                        toneCurve: merged?.toneCurve,
                        masks: merged?.localAdjustments,
                        watermarkLayers: merged?.watermarkLayers,
                        hslAdjustments: merged?.hslAdjustments,
                        layerOrder: merged?.layerOrder,
                        anonymizer: merged?.anonymizer,
                        unparsedMaskCorrections: merged?.unparsedMaskCorrections,
                        replaceCameraRawBlock: true
                    )
                    let report = try await writeEngine.writeDevelopFields(
                        fields,
                        to: [url],
                        structuredData: structured,
                        allowsCredentialedEmbed: allowsCredentialedEmbed
                    )
                    if let message = report.message {
                        outcome.failures[url] = message
                        continue
                    }
                    outcome.beforeByURL[url] = base
                    outcome.mergedByURL[url] = merged
                }
            } catch {
                outcome.failures[url] = error.localizedDescription
            }
        }

        return outcome
    }
}
