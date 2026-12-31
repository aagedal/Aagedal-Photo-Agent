import Accelerate
import CoreGraphics
import CoreImage
import Foundation
import simd
import Vision

/// Execution tier for Auto Draft.
/// - `fast`: Sub-second algorithmic + Vision Face Landmarks + Saliency pipeline.
/// - `advanced`: Adds Apple Vision foreground subject/background segmentation, scene
///   classification priors, and optional local Vision-Language Model semantic guidance.
nonisolated enum AutoDevelopDraftMode: String, Equatable, Sendable, CaseIterable {
    case fast
    case advanced

    var displayName: String {
        switch self {
        case .fast: return String(localized: "Fast")
        case .advanced: return String(localized: "Advanced")
        }
    }
}

/// High-confidence scene priors inferred by Apple Vision `VNClassifyImageRequest` in Advanced mode.
nonisolated struct AutoDevelopScenePrior: Equatable, Sendable {
    var isGoldenHourOrSunset: Bool = false
    var isNightOrStage: Bool = false
    var isSnowOrIce: Bool = false
    var isIndoorRoom: Bool = false
    var labels: [String] = []

    var hasAnyPrior: Bool {
        isGoldenHourOrSunset || isNightOrStage || isSnowOrIce || isIndoorRoom
    }
}

/// Controls which adjustment stages `AutoDevelopDraftService` computes and writes.
nonisolated struct AutoDevelopDraftOptions: Equatable, Sendable {
    var adjustWhiteBalance: Bool = true
    var adjustTone: Bool = true
    var adjustColor: Bool = true
    var useFaceDetection: Bool = true
    var mode: AutoDevelopDraftMode = .fast

    static let all = AutoDevelopDraftOptions()
    static let advanced = AutoDevelopDraftOptions(mode: .advanced)
    static let toneOnly = AutoDevelopDraftOptions(adjustWhiteBalance: false, adjustTone: true, adjustColor: false)
    static let whiteBalanceOnly = AutoDevelopDraftOptions(adjustWhiteBalance: true, adjustTone: false, adjustColor: false)
    static let colorOnly = AutoDevelopDraftOptions(adjustWhiteBalance: false, adjustTone: false, adjustColor: true)

    var actionName: String {
        let base: String
        switch (adjustWhiteBalance, adjustTone, adjustColor) {
        case (true, true, true):
            base = String(localized: "Auto Draft")
        case (false, true, false):
            base = String(localized: "Auto Tone")
        case (true, false, false):
            base = String(localized: "Auto White Balance")
        case (false, false, true):
            base = String(localized: "Auto Color")
        default:
            base = String(localized: "Auto Draft")
        }
        return mode == .advanced ? String(localized: "\(base) (Advanced)") : base
    }
}

/// Image metadata needed by the headless solver to map results onto the exact Develop pipeline
/// (matching `MetalEditPipeline`, `ToneCurveGenerator`, and `DevelopWhiteBalanceSessionCoordinator`).
nonisolated struct AutoDevelopSourceContext: Equatable, Sendable {
    var usesIncrementalWhiteBalance: Bool
    var asShotNeutralTemperature: Double
    var asShotNeutralTint: Double
    var sourceHasHDRHeadroom: Bool
    var exifOrientation: Int

    init(
        usesIncrementalWhiteBalance: Bool = true,
        asShotNeutralTemperature: Double = 6_500,
        asShotNeutralTint: Double = 0,
        sourceHasHDRHeadroom: Bool = false,
        exifOrientation: Int = 1
    ) {
        self.usesIncrementalWhiteBalance = usesIncrementalWhiteBalance
        self.asShotNeutralTemperature = asShotNeutralTemperature
        self.asShotNeutralTint = asShotNeutralTint
        self.sourceHasHDRHeadroom = sourceHasHDRHeadroom
        self.exifOrientation = exifOrientation
    }
}

/// Summary of what the solver measured and produced, suitable for UI notices and unit tests.
nonisolated struct AutoDevelopDiagnostics: Equatable, Sendable {
    var mode: AutoDevelopDraftMode = .fast
    var detectedFaceCount: Int = 0
    var primaryFaceCount: Int = 0
    var usedFaceExposure: Bool = false
    var usedForegroundMask: Bool = false
    var usedSaliencyFallback: Bool = false
    var usedSceneClassification: Bool = false
    var usedVLMGuidance: Bool = false
    var faceLumaBefore: Float?
    var faceLumaAfter: Float?
    var facePeakAfter: Float?
    var faceContainsBrightestHighlight: Bool = false
    var targetFaceLuma: Float?
    var blackPointBefore: Float = 0
    var blackPointAfter: Float = 0
    var whitePointBefore: Float = 0
    var whitePointAfter: Float = 0
    var medianChromaBefore: Float = 0
    var medianChromaAfter: Float = 0
    var solvedTemperatureKelvin: Double?
    var solvedTint: Double?
    /// Concise reasons why Auto Draft is less confident in this image and recommends a quick manual check.
    var reviewReasons: [String] = []

    var needsReview: Bool { !reviewReasons.isEmpty }
    var reviewSummary: String? {
        reviewReasons.isEmpty ? nil : reviewReasons.joined(separator: "; ")
    }

    var summaryNotice: String {
        var parts: [String] = []
        if mode == .advanced {
            parts.append(usedVLMGuidance ? String(localized: "Advanced + AI") : String(localized: "Advanced"))
        }
        if usedFaceExposure, let after = faceLumaAfter, after.isFinite {
            let pct = Int((min(max(after, 0), 10) * 100).rounded())
            parts.append(primaryFaceCount == 1
                ? String(localized: "1 face · \(pct)%")
                : String(localized: "\(primaryFaceCount) faces · \(pct)%"))
        } else if usedForegroundMask {
            parts.append(String(localized: "subject mask"))
        } else if usedSaliencyFallback {
            parts.append(String(localized: "subject tone"))
        } else {
            parts.append(String(localized: "scene tone"))
        }
        let safeBlack = blackPointAfter.isFinite ? min(max(blackPointAfter, 0), 10) : 0
        let safeWhite = whitePointAfter.isFinite ? min(max(whitePointAfter, 0), 10) : 0
        let bPct = Int((safeBlack * 100).rounded())
        let wPct = Int((safeWhite * 100).rounded())
        parts.append("\(bPct)–\(wPct)%")
        return String(localized: "Auto draft (\(parts.joined(separator: ", ")))")
    }
}

/// Output of one auto-draft solve.
nonisolated struct AutoDevelopDraftResult: Equatable, Sendable {
    /// Proposed global adjustments (only fields enabled by `options` are populated;
    /// zero/neutral values are stored as `nil` to match `DevelopSettingsMutation`).
    var settings: CameraRawSettings
    var diagnostics: AutoDevelopDiagnostics

    /// Merges only the stages requested in `options` onto an existing `CameraRawSettings`
    /// while preserving crop, local masks, watermarks, HSL, film emulation, and HDR mode.
    func applying(
        to existing: CameraRawSettings?,
        options: AutoDevelopDraftOptions,
        usesIncrementalWhiteBalance: Bool
    ) -> CameraRawSettings {
        var updated = existing ?? CameraRawSettings()
        if options.adjustWhiteBalance {
            updated.whiteBalance = settings.whiteBalance
            if usesIncrementalWhiteBalance {
                updated.incrementalTemperature = settings.incrementalTemperature
                updated.incrementalTint = settings.incrementalTint
                updated.temperature = nil
                updated.tint = nil
            } else {
                updated.temperature = settings.temperature
                updated.tint = settings.tint
                updated.incrementalTemperature = nil
                updated.incrementalTint = nil
            }
        }
        if options.adjustTone {
            updated.exposure2012 = settings.exposure2012
            updated.contrast2012 = settings.contrast2012
            updated.highlights2012 = settings.highlights2012
            updated.shadows2012 = settings.shadows2012
            updated.whites2012 = settings.whites2012
            updated.blacks2012 = settings.blacks2012
        }
        if options.adjustColor {
            // Auto Draft adjusts Saturation only — Vibrance is left untouched because
            // selective low-chroma boosting can shift near-neutral color balance and over-saturate skin.
            updated.saturation = settings.saturation
        }
        return updated
    }
}

/// Pre-extracted linear extended-sRGB pixel sample bundle consumed by the pure solver.
/// Separating extraction from solving makes the algorithm fast, deterministic, headless
/// (ready for future background batch execution from the Browser), and directly unit-testable.
nonisolated struct AutoDevelopAnalysisSample: Sendable {
    let width: Int
    let height: Int
    /// Row-major top-down linear extended-sRGB pixels matching `CIContext.render(toBitmap:)`.
    let linearPixels: [SIMD3<Float>]
    /// Linear extended-sRGB pixels sampled from primary face skin regions (cheeks/mid-forehead).
    let faceSkinPixels: [SIMD3<Float>]
    /// Linear extended-sRGB pixels covering cheeks, nose, and upper forehead for highlight protection.
    /// Defaults to `faceSkinPixels` when not separately supplied.
    let faceHighlightPixels: [SIMD3<Float>]
    /// Linear extended-sRGB pixels from salient subject regions (used when no faces exist).
    let salientPixels: [SIMD3<Float>]
    /// Foreground subject pixels extracted by Vision instance segmentation (Advanced mode).
    let foregroundPixels: [SIMD3<Float>]
    /// Background pixels outside the foreground subject mask (Advanced mode).
    let backgroundPixels: [SIMD3<Float>]
    /// Scene classification priors from Vision (Advanced mode).
    let scenePrior: AutoDevelopScenePrior
    /// Optional semantic scene advice from a local Vision-Language Model (Advanced mode).
    var vlmGuidance: AutoDevelopVLMGuidance?
    let detectedFaceCount: Int
    let primaryFaceCount: Int
    /// Sum of normalized Vision bounding-box areas for primary face(s) in `0...1`.
    /// Vision's face box covers the face only (excluding hair/neck/shoulders), so ~0.06 is a
    /// head-and-shoulders portrait and >= 0.10 is a close-up portrait where the face dominates.
    let primaryFaceAreaFraction: Float
    let context: AutoDevelopSourceContext

    init(
        width: Int,
        height: Int,
        linearPixels: [SIMD3<Float>],
        faceSkinPixels: [SIMD3<Float>] = [],
        faceHighlightPixels: [SIMD3<Float>]? = nil,
        salientPixels: [SIMD3<Float>] = [],
        foregroundPixels: [SIMD3<Float>] = [],
        backgroundPixels: [SIMD3<Float>] = [],
        scenePrior: AutoDevelopScenePrior = AutoDevelopScenePrior(),
        vlmGuidance: AutoDevelopVLMGuidance? = nil,
        detectedFaceCount: Int = 0,
        primaryFaceCount: Int = 0,
        primaryFaceAreaFraction: Float = 0,
        context: AutoDevelopSourceContext = AutoDevelopSourceContext()
    ) {
        self.width = width
        self.height = height
        self.linearPixels = linearPixels
        self.faceSkinPixels = faceSkinPixels
        self.faceHighlightPixels = faceHighlightPixels ?? faceSkinPixels
        self.salientPixels = salientPixels
        self.foregroundPixels = foregroundPixels
        self.backgroundPixels = backgroundPixels
        self.scenePrior = scenePrior
        self.vlmGuidance = vlmGuidance
        self.detectedFaceCount = detectedFaceCount
        self.primaryFaceCount = primaryFaceCount
        self.primaryFaceAreaFraction = primaryFaceAreaFraction
        self.context = context
    }
}

/// Algorithmic, face-aware automatic first-draft develop solver.
///
/// Mirrors the exact linear extended-sRGB pipeline used by `EditAdjustments.metal`,
/// `ToneCurveGenerator`, and `ScopeShaders.metal`:
///   1. White Balance (Bradford-like 3x3 matrix from `CITemperatureAndTint`)
///   2. Tone LUT (`exposure2012`, `contrast2012`, `blacks2012`, `shadows2012`,
///      `highlights2012`, `whites2012`) + highlight desaturation
///   3. Vibrance & Saturation
///   4. SDR output tonemap (when `sourceHasHDRHeadroom` is true)
///
/// Outputs standard `CameraRawSettings` so every computed value remains editable with
/// the regular Develop sliders and persists via the existing XMP sidecar pipeline.
nonisolated struct AutoDevelopDraftService: Sendable {

    // MARK: - Shared Color Spaces & Contexts

    private static let linearColorSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private static let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Dedicated non-caching Core Image context for linear analysis readbacks and 1×1 WB basis solves.
    private static let analysisCIContext = CIContext(options: [
        .workingFormat: CIFormat.RGBAf,
        .workingColorSpace: linearColorSpace,
        .cacheIntermediates: false,
    ])

    /// Skin-tone line angle in BT.709 (Cb, Cr) plane — exact match to `ScopeRenderService` & `ScopeShaders.metal`.
    static let vectorscopeSkinAngle: Float = 2.146
    private static let skinDirCos: Float = cosf(vectorscopeSkinAngle)
    private static let skinDirSin: Float = sinf(vectorscopeSkinAngle)
    /// Natural human skin-tone angular corridor around the vectorscope skin-tone line (`123.0°`).
    /// Positive offsets rotate toward yellow-green; negative offsets rotate toward red-magenta.
    static let skinCorridorMaxGreenOffset: Float = 0.035    // +2.0° (~125.0°)
    static let skinCorridorMaxMagentaOffset: Float = -0.087 // -5.0° (~118.0°)
    private static let skinCorridorGreenTargetOffset: Float = 0.026   // +1.5° (~124.5°)
    private static let skinCorridorMagentaTargetOffset: Float = -0.052 // -3.0° (~120.0°)

    private static let maxAnalysisDimension: CGFloat = 384
    private static let maxVisionDimension: CGFloat = 1280

    // MARK: - High-Level Image Entry Point (Develop & Future Background Batch)

    /// Analyzes a display-oriented source `CIImage` and produces a first-draft `CameraRawSettings`.
    /// When `existingSettings` is provided and only a subset of `options` is enabled (e.g. Tone Only),
    /// existing upstream adjustments (such as manual White Balance) are respected during the solve.
    func generateDraft(
        for sourceImage: CIImage,
        context: AutoDevelopSourceContext,
        existingSettings: CameraRawSettings? = nil,
        options: AutoDevelopDraftOptions = .all
    ) -> AutoDevelopDraftResult? {
        guard let cropped = Self.prepareAnalysisImage(
            from: sourceImage,
            existingSettings: existingSettings,
            exifOrientation: context.exifOrientation
        ) else {
            return nil
        }
        let hasActiveRedaction = existingSettings?.hasActiveRedaction == true
        var effectiveOptions = options
        if hasActiveRedaction {
            // Respect active Anonymizer redactions: never sample redacted face pixels.
            effectiveOptions.useFaceDetection = false
        }
        guard let extracted = extractSampleWithVisionImage(
            from: cropped,
            context: context,
            options: effectiveOptions
        ) else {
            return nil
        }
        return solve(from: extracted.sample, existingSettings: existingSettings, options: effectiveOptions)
    }

    /// Async entry point supporting Advanced Mode's optional local VLM semantic guidance
    /// alongside Vision foreground segmentation and scene classification.
    func generateDraftAsync(
        for sourceImage: CIImage,
        context: AutoDevelopSourceContext,
        existingSettings: CameraRawSettings? = nil,
        options: AutoDevelopDraftOptions = .all,
        vlmAdvisor: AutoDevelopVLMAdvisor = .disabled
    ) async -> AutoDevelopDraftResult? {
        guard let cropped = Self.prepareAnalysisImage(
            from: sourceImage,
            existingSettings: existingSettings,
            exifOrientation: context.exifOrientation
        ) else {
            return nil
        }
        let hasActiveRedaction = existingSettings?.hasActiveRedaction == true
        var effectiveOptions = options
        if hasActiveRedaction {
            // Privacy fail-closed invariant: never send unredacted pixels to VLM backends
            // or sample face pixels when an Anonymizer redaction is active.
            effectiveOptions.useFaceDetection = false
        }
        guard let extracted = extractSampleWithVisionImage(
            from: cropped,
            context: context,
            options: effectiveOptions
        ) else {
            return nil
        }
        var sample = extracted.sample
        if effectiveOptions.mode == .advanced,
           !hasActiveRedaction,
           let sceneImage = extracted.sceneCGImage,
           !Task.isCancelled {
            sample.vlmGuidance = await vlmAdvisor.advise(sceneImage)
        }
        guard !Task.isCancelled else { return nil }
        return solve(from: sample, existingSettings: existingSettings, options: effectiveOptions)
    }

    // MARK: - Sample Extraction (Linear Buffer + Apple Vision)

    private static func isValidAnalysisExtent(_ extent: CGRect) -> Bool {
        !extent.isNull && !extent.isEmpty && !extent.isInfinite
            && extent.origin.x.isFinite && extent.origin.y.isFinite
            && extent.width.isFinite && extent.height.isFinite
            && extent.width >= 2 && extent.height >= 2
    }

    private static func prepareAnalysisImage(
        from sourceImage: CIImage,
        existingSettings: CameraRawSettings?,
        exifOrientation: Int
    ) -> CIImage? {
        guard isValidAnalysisExtent(sourceImage.extent) else { return nil }
        var working = sourceImage
        if let existingSettings, existingSettings.crop?.isEffectiveCrop == true {
            working = CameraRawCropApplier.applyCrop(
                to: working,
                originalExtent: working.extent,
                settings: existingSettings,
                exifOrientation: exifOrientation
            )
        }
        let extent = working.extent
        guard isValidAnalysisExtent(extent) else { return nil }
        return working.transformed(
            by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y)
        )
    }

    func extractSample(
        from image: CIImage,
        context: AutoDevelopSourceContext,
        options: AutoDevelopDraftOptions = .all
    ) -> AutoDevelopAnalysisSample? {
        extractSampleWithVisionImage(from: image, context: context, options: options)?.sample
    }

    private func extractSampleWithVisionImage(
        from image: CIImage,
        context: AutoDevelopSourceContext,
        options: AutoDevelopDraftOptions = .all
    ) -> (sample: AutoDevelopAnalysisSample, sceneCGImage: CGImage?)? {
        let rawExtent = image.extent
        guard Self.isValidAnalysisExtent(rawExtent) else { return nil }
        let normalizedImage = (rawExtent.origin == .zero)
            ? image
            : image.transformed(by: CGAffineTransform(translationX: -rawExtent.origin.x, y: -rawExtent.origin.y))
        let extent = normalizedImage.extent
        guard Self.isValidAnalysisExtent(extent) else { return nil }

        // 1. Render compact linear extended-sRGB RGBAf grid (preserves RAW headroom > 1.0).
        let scale = min(Self.maxAnalysisDimension / extent.width, Self.maxAnalysisDimension / extent.height, 1.0)
        let width = max(2, Int((extent.width * scale).rounded()))
        let height = max(2, Int((extent.height * scale).rounded()))
        let scaled = normalizedImage.transformed(by: CGAffineTransform(scaleX: CGFloat(width) / extent.width,
                                                                       y: CGFloat(height) / extent.height))
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        var rgba = [Float](repeating: 0, count: width * height * 4)
        Self.analysisCIContext.render(
            scaled,
            toBitmap: &rgba,
            rowBytes: width * 4 * MemoryLayout<Float>.size,
            bounds: bounds,
            format: .RGBAf,
            colorSpace: Self.linearColorSpace
        )

        var linearPixels = [SIMD3<Float>]()
        linearPixels.reserveCapacity(width * height)
        var lumaScratch = [Float]()
        lumaScratch.reserveCapacity(width * height)
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let p = SIMD3<Float>(rgba[i], rgba[i + 1], rgba[i + 2])
            if p.x.isFinite && p.y.isFinite && p.z.isFinite {
                linearPixels.append(p)
                let y = max(0, 0.2126 * p.x + 0.7152 * p.y + 0.0722 * p.z)
                lumaScratch.append(y)
            } else {
                linearPixels.append(.zero)
                lumaScratch.append(0)
            }
        }
        guard !linearPixels.isEmpty else { return nil }

        // 2. Run Apple Vision face landmarks (plus foreground segmentation + scene classification
        // in Advanced mode, and saliency fallback when no faces exist) on a fast sRGB working image.
        var faceSkinPixels: [SIMD3<Float>] = []
        var faceHighlightPixels: [SIMD3<Float>] = []
        var salientPixels: [SIMD3<Float>] = []
        var foregroundPixels: [SIMD3<Float>] = []
        var backgroundPixels: [SIMD3<Float>] = []
        var scenePrior = AutoDevelopScenePrior()
        var detectedFaceCount = 0
        var primaryFaceCount = 0
        var primaryFaceAreaFraction: Float = 0
        var sceneImageOut: CGImage?

        if options.useFaceDetection || options.adjustTone || options.mode == .advanced {
            if let visionImages = renderVisionWorkingImages(
                from: normalizedImage,
                linearLumaMedian: Self.percentile(lumaScratch, 0.50),
                hasHDRHeadroom: context.sourceHasHDRHeadroom,
                needsUnboostedSceneImage: options.mode == .advanced
            ) {
                let detectionImage = visionImages.detection
                let sceneImage = visionImages.scene
                sceneImageOut = sceneImage
                if options.useFaceDetection {
                    let faceExtraction = detectPrimaryFaceSkinPixels(
                        in: detectionImage,
                        linearPixels: linearPixels,
                        gridWidth: width,
                        gridHeight: height
                    )
                    detectedFaceCount = faceExtraction.detectedCount
                    primaryFaceCount = faceExtraction.primaryCount
                    primaryFaceAreaFraction = faceExtraction.primaryAreaFraction
                    faceSkinPixels = faceExtraction.skinPixels
                    faceHighlightPixels = faceExtraction.highlightPixels
                }

                if options.mode == .advanced {
                    let fgBg = detectForegroundAndBackgroundPixels(
                        in: detectionImage,
                        linearPixels: linearPixels,
                        gridWidth: width,
                        gridHeight: height
                    )
                    foregroundPixels = fgBg.foreground
                    backgroundPixels = fgBg.background
                    // Classify scene on the unboosted, SDR-tonemapped image so dark/night scenes
                    // are not misclassified as bright daylight due to the Vision face-detection lift.
                    scenePrior = classifyScene(in: sceneImage)
                }

                if faceSkinPixels.isEmpty && foregroundPixels.isEmpty, options.adjustTone {
                    salientPixels = detectSalientSubjectPixels(
                        in: detectionImage,
                        linearPixels: linearPixels,
                        gridWidth: width,
                        gridHeight: height
                    )
                }
            }
        }

        let sample = AutoDevelopAnalysisSample(
            width: width,
            height: height,
            linearPixels: linearPixels,
            faceSkinPixels: faceSkinPixels,
            faceHighlightPixels: faceHighlightPixels,
            salientPixels: salientPixels,
            foregroundPixels: foregroundPixels,
            backgroundPixels: backgroundPixels,
            scenePrior: scenePrior,
            detectedFaceCount: detectedFaceCount,
            primaryFaceCount: primaryFaceCount,
            primaryFaceAreaFraction: primaryFaceAreaFraction,
            context: context
        )
        return (sample, sceneImageOut)
    }

    /// Creates fast SDR sRGB `CGImage`s for Vision and optional VLM analysis:
    /// - `detection`: applies a temporary preview exposure lift on heavily underexposed frames
    ///   so Vision face landmarks and foreground masks still lock on.
    /// - `scene`: always unboosted (and SDR-tonemapped when `hasHDRHeadroom` is true) so scene
    ///   classification and VLM advice see true scene brightness and highlight detail.
    /// Reuses a single `CGImage` whenever no dark lift or HDR tonemap is needed.
    private func renderVisionWorkingImages(
        from image: CIImage,
        linearLumaMedian: Float,
        hasHDRHeadroom: Bool,
        needsUnboostedSceneImage: Bool
    ) -> (detection: CGImage, scene: CGImage)? {
        let extent = image.extent
        let scale = min(Self.maxVisionDimension / extent.width, Self.maxVisionDimension / extent.height, 1.0)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))

        let needsDarkBoost = linearLumaMedian > 1e-4 && linearLumaMedian < 0.06
        var detectionWorking = scaled
        if needsDarkBoost {
            let boostEV = min(max(log2f(0.14 / linearLumaMedian), 0.5), 2.5)
            if let exposureFilter = CIFilter(name: "CIExposureAdjust") {
                exposureFilter.setValue(scaled, forKey: kCIInputImageKey)
                exposureFilter.setValue(boostEV, forKey: kCIInputEVKey)
                if let boosted = exposureFilter.outputImage {
                    detectionWorking = boosted
                }
            }
        }

        guard let detectionCGImage = Self.analysisCIContext.createCGImage(
            detectionWorking,
            from: detectionWorking.extent,
            format: .RGBA8,
            colorSpace: Self.srgbColorSpace
        ) else {
            return nil
        }

        guard needsUnboostedSceneImage && (needsDarkBoost || hasHDRHeadroom) else {
            return (detectionCGImage, detectionCGImage)
        }

        let sceneCGImage: CGImage?
        if hasHDRHeadroom {
            sceneCGImage = Self.renderSDRTonemappedCGImage(from: image, maxDimension: 512)
        } else {
            sceneCGImage = Self.analysisCIContext.createCGImage(
                scaled,
                from: scaled.extent,
                format: .RGBA8,
                colorSpace: Self.srgbColorSpace
            )
        }
        return (detectionCGImage, sceneCGImage ?? detectionCGImage)
    }

    private static func renderSDRTonemappedCGImage(from image: CIImage, maxDimension: CGFloat) -> CGImage? {
        let extent = image.extent
        guard isValidAnalysisExtent(extent) else { return nil }
        let scale = min(maxDimension / extent.width, maxDimension / extent.height, 1.0)
        let width = max(2, Int((extent.width * scale).rounded()))
        let height = max(2, Int((extent.height * scale).rounded()))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: CGFloat(width) / extent.width,
                                                             y: CGFloat(height) / extent.height))
        var rgbaF = [Float](repeating: 0, count: width * height * 4)
        analysisCIContext.render(
            scaled,
            toBitmap: &rgbaF,
            rowBytes: width * 4 * MemoryLayout<Float>.size,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            format: .RGBAf,
            colorSpace: linearColorSpace
        )

        var rgba8 = [UInt8](repeating: 255, count: width * height * 4)
        for i in stride(from: 0, to: rgbaF.count, by: 4) {
            let r = linearToSRGB(ToneCurveGenerator.sdrOutputToneMap(rgbaF[i].isFinite ? rgbaF[i] : 0))
            let g = linearToSRGB(ToneCurveGenerator.sdrOutputToneMap(rgbaF[i + 1].isFinite ? rgbaF[i + 1] : 0))
            let b = linearToSRGB(ToneCurveGenerator.sdrOutputToneMap(rgbaF[i + 2].isFinite ? rgbaF[i + 2] : 0))
            rgba8[i] = UInt8(min(max(Int((r * 255.0).rounded()), 0), 255))
            rgba8[i + 1] = UInt8(min(max(Int((g * 255.0).rounded()), 0), 255))
            rgba8[i + 2] = UInt8(min(max(Int((b * 255.0).rounded()), 0), 255))
            rgba8[i + 3] = 255
        }

        let data = Data(rgba8)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: srgbColorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private struct FaceSkinExtraction {
        var detectedCount: Int
        var primaryCount: Int
        var primaryAreaFraction: Float
        var skinPixels: [SIMD3<Float>]
        var highlightPixels: [SIMD3<Float>]
    }

    private func detectPrimaryFaceSkinPixels(
        in cgImage: CGImage,
        linearPixels: [SIMD3<Float>],
        gridWidth: Int,
        gridHeight: Int
    ) -> FaceSkinExtraction {
        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return FaceSkinExtraction(detectedCount: 0, primaryCount: 0, primaryAreaFraction: 0, skinPixels: [], highlightPixels: [])
        }
        guard let observations = request.results, !observations.isEmpty else {
            return FaceSkinExtraction(detectedCount: 0, primaryCount: 0, primaryAreaFraction: 0, skinPixels: [], highlightPixels: [])
        }

        // Filter out tiny crowd background faces and low-confidence detections.
        struct ScoredFace {
            let observation: VNFaceObservation
            let weight: Float
        }

        var scored: [ScoredFace] = []
        for obs in observations {
            guard obs.confidence >= 0.55 else { continue }
            let box = obs.boundingBox
            let maxSide = max(box.width, box.height)
            guard maxSide >= 0.04 || (obs.confidence >= 0.70 && maxSide >= 0.030) else { continue }
            let area = Float(box.width * box.height)
            let cx = Float(box.midX) - 0.5
            let cy = Float(box.midY) - 0.5
            let dist = hypotf(cx, cy) // 0 at center, ~0.707 at corners
            let centrality = max(0.35, 1.0 - 0.65 * dist)
            let weight = sqrtf(area) * centrality * obs.confidence
            scored.append(ScoredFace(observation: obs, weight: weight))
        }

        guard let maxWeight = scored.map(\.weight).max(), maxWeight > 0 else {
            return FaceSkinExtraction(detectedCount: observations.count, primaryCount: 0, primaryAreaFraction: 0, skinPixels: [], highlightPixels: [])
        }

        // Keep primary subject face(s) — prominent faces within 35% of the top face's score.
        let primaryFaces = scored
            .filter { $0.weight >= maxWeight * 0.35 }
            .sorted { $0.weight > $1.weight }
            .prefix(4)

        var skinPixels: [SIMD3<Float>] = []
        var highlightPixels: [SIMD3<Float>] = []
        var primaryAreaFraction: Float = 0
        for item in primaryFaces {
            let box = item.observation.boundingBox
            primaryAreaFraction += Float(box.width * box.height)
            let samples = sampleSkinPixels(
                for: item.observation,
                linearPixels: linearPixels,
                gridWidth: gridWidth,
                gridHeight: gridHeight
            )
            skinPixels.append(contentsOf: samples.skin)
            highlightPixels.append(contentsOf: samples.highlights)
        }

        return FaceSkinExtraction(
            detectedCount: observations.count,
            primaryCount: primaryFaces.count,
            primaryAreaFraction: min(primaryAreaFraction, 1.0),
            skinPixels: skinPixels,
            highlightPixels: highlightPixels
        )
    }

    /// Converts a Vision bottom-left normalized Y coordinate (0 = bottom, 1 = top) to a
    /// top-down `CIContext.render(toBitmap:)` row index (0 = top, height - 1 = bottom).
    static func topDownRow(forVisionY visionY: CGFloat, height: Int) -> Int {
        min(max(Int(((1.0 - visionY) * CGFloat(height)).rounded(.down)), 0), height - 1)
    }

    /// Converts a top-down buffer row center back to a Vision bottom-left normalized Y coordinate.
    static func visionY(forTopDownRow row: Int, height: Int) -> CGFloat {
        1.0 - (CGFloat(row) + 0.5) / CGFloat(height)
    }

    /// Samples cheek and forehead skin regions from a Vision face observation.
    /// Vision `boundingBox` uses normalized bottom-left coordinates `(0...1)`, whereas
    /// `CIContext.render(toBitmap:)` writes row 0 at the TOP of the image — so Y is flipped
    /// via `topDownRow(forVisionY:height:)` / `visionY(forTopDownRow:height:)`.
    /// Returns both the inner cheek/mid-forehead skin samples (for exposure/WB) and a forehead-extended
    /// highlight sample set (reaching up to `1.12 × box.height` since Vision face boxes often stop below
    /// the upper forehead where directional key-light hotspots live).
    private func sampleSkinPixels(
        for observation: VNFaceObservation,
        linearPixels: [SIMD3<Float>],
        gridWidth: Int,
        gridHeight: Int
    ) -> (skin: [SIMD3<Float>], highlights: [SIMD3<Float>]) {
        let box = observation.boundingBox
        // Exclusion boxes around eyes and mouth (in Vision bottom-left normalized coordinates) so
        // dark pupils, eyelashes, sunglasses, beards, and open mouths don't skew skin exposure/hue.
        var exclusions: [CGRect] = []
        if let landmarks = observation.landmarks {
            let featureRegions = [
                landmarks.leftEye,
                landmarks.rightEye,
                landmarks.leftEyebrow,
                landmarks.rightEyebrow,
                landmarks.outerLips,
                landmarks.innerLips,
            ].compactMap { $0 }

            for region in featureRegions {
                let pts = region.normalizedPoints
                guard !pts.isEmpty else { continue }
                var minX = CGFloat.greatestFiniteMagnitude
                var maxX = -CGFloat.greatestFiniteMagnitude
                var minY = CGFloat.greatestFiniteMagnitude
                var maxY = -CGFloat.greatestFiniteMagnitude
                for p in pts {
                    let ix = box.origin.x + p.x * box.width
                    let iy = box.origin.y + p.y * box.height
                    minX = min(minX, ix); maxX = max(maxX, ix)
                    minY = min(minY, iy); maxY = max(maxY, iy)
                }
                let padX = box.width * 0.04
                let padY = box.height * 0.035
                exclusions.append(CGRect(
                    x: minX - padX,
                    y: minY - padY,
                    width: (maxX - minX) + 2 * padX,
                    height: (maxY - minY) + 2 * padY
                ))
            }
        }

        // Inner face ellipse centered slightly above vertical center (favors cheeks & lower/mid forehead,
        // avoids hair top edge, ears, and beard/chin bottom edge).
        let centerX = box.origin.x + box.width * 0.50
        let centerY = box.origin.y + box.height * 0.54
        let radiusX = box.width * 0.34
        let radiusY = box.height * 0.36

        // Forehead-extended highlight ellipse (Vision bottom-left origin: larger Y = higher on forehead).
        // Captures upper-forehead and cheekbone specular hotspots for p95/p99 highlight protection.
        let hlCenterY = box.origin.y + box.height * 0.68
        let hlRadiusX = box.width * 0.34
        let hlRadiusY = box.height * 0.44

        let minVisionY = min(centerY - radiusY, hlCenterY - hlRadiusY)
        let maxVisionY = max(centerY + radiusY, hlCenterY + hlRadiusY)

        let minCol = max(0, Int(floor((centerX - max(radiusX, hlRadiusX)) * CGFloat(gridWidth))))
        let maxCol = min(gridWidth - 1, Int(ceil((centerX + max(radiusX, hlRadiusX)) * CGFloat(gridWidth))))
        // Top-down buffer rows: higher Vision Y maps to smaller row index.
        let minRow = Self.topDownRow(forVisionY: maxVisionY, height: gridHeight)
        let maxRow = Self.topDownRow(forVisionY: minVisionY, height: gridHeight)
        guard minCol <= maxCol, minRow <= maxRow else { return ([], []) }

        var rawSamples: [SIMD3<Float>] = []
        var highlightSamples: [SIMD3<Float>] = []
        rawSamples.reserveCapacity((maxCol - minCol + 1) * (maxRow - minRow + 1))
        highlightSamples.reserveCapacity((maxCol - minCol + 1) * (maxRow - minRow + 1))

        for row in minRow...maxRow {
            let ny = Self.visionY(forTopDownRow: row, height: gridHeight)
            for col in minCol...maxCol {
                let nx = (CGFloat(col) + 0.5) / CGFloat(gridWidth)
                let dx = (nx - centerX) / max(radiusX, 1e-4)
                let dy = (ny - centerY) / max(radiusY, 1e-4)
                let inSkin = dx * dx + dy * dy <= 1.0

                let hdx = (nx - centerX) / max(hlRadiusX, 1e-4)
                let hdy = (ny - hlCenterY) / max(hlRadiusY, 1e-4)
                let inHighlight = inSkin || (hdx * hdx + hdy * hdy <= 1.0)
                guard inHighlight else { continue }

                let pt = CGPoint(x: nx, y: ny)
                if exclusions.contains(where: { $0.contains(pt) }) { continue }

                let pixel = linearPixels[row * gridWidth + col]
                if inSkin {
                    rawSamples.append(pixel)
                }
                highlightSamples.append(pixel)
            }
        }

        // If the face was tiny and exclusions ate all pixels, fall back to a central 3×3 sample.
        if rawSamples.count < 4 {
            let cx = min(max(Int((box.midX * CGFloat(gridWidth)).rounded()), 0), gridWidth - 1)
            let cy = Self.topDownRow(forVisionY: box.midY, height: gridHeight)
            for r in max(0, cy - 1)...min(gridHeight - 1, cy + 1) {
                for c in max(0, cx - 1)...min(gridWidth - 1, cx + 1) {
                    let pixel = linearPixels[r * gridWidth + c]
                    rawSamples.append(pixel)
                    highlightSamples.append(pixel)
                }
            }
        }

        return (rawSamples, highlightSamples.isEmpty ? rawSamples : highlightSamples)
    }

    private func detectSalientSubjectPixels(
        in cgImage: CGImage,
        linearPixels: [SIMD3<Float>],
        gridWidth: Int,
        gridHeight: Int
    ) -> [SIMD3<Float>] {
        let request = VNGenerateAttentionBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }
        guard let observation = request.results?.first,
              let objects = observation.salientObjects, !objects.isEmpty else {
            return []
        }

        var pixels: [SIMD3<Float>] = []
        for obj in objects.prefix(2) {
            let box = obj.boundingBox
            let minCol = max(0, Int(floor(box.minX * CGFloat(gridWidth))))
            let maxCol = min(gridWidth - 1, Int(ceil(box.maxX * CGFloat(gridWidth))))
            let minRow = Self.topDownRow(forVisionY: box.maxY, height: gridHeight)
            let maxRow = Self.topDownRow(forVisionY: box.minY, height: gridHeight)
            guard minCol <= maxCol, minRow <= maxRow else { continue }
            let strideStep = max(1, ((maxCol - minCol + 1) * (maxRow - minRow + 1)) / 4_000)
            var idx = 0
            for row in minRow...maxRow {
                for col in minCol...maxCol {
                    if idx % strideStep == 0 {
                        pixels.append(linearPixels[row * gridWidth + col])
                    }
                    idx += 1
                }
            }
        }
        return pixels
    }

    /// Advanced Mode: separates foreground subject pixels from background pixels using Apple
    /// Vision's built-in `VNGenerateForegroundInstanceMaskRequest` (~25–50 ms on Neural Engine).
    private func detectForegroundAndBackgroundPixels(
        in cgImage: CGImage,
        linearPixels: [SIMD3<Float>],
        gridWidth: Int,
        gridHeight: Int
    ) -> (foreground: [SIMD3<Float>], background: [SIMD3<Float>]) {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return ([], [])
        }
        guard let observation = request.results?.first,
              !observation.allInstances.isEmpty,
              let maskBuffer = try? observation.generateScaledMaskForImage(
                forInstances: observation.allInstances,
                from: handler
              ) else {
            return ([], [])
        }

        return Self.sampleForegroundMaskBuffer(
            maskBuffer,
            linearPixels: linearPixels,
            gridWidth: gridWidth,
            gridHeight: gridHeight
        )
    }

    static func sampleForegroundMaskBuffer(
        _ maskBuffer: CVPixelBuffer,
        linearPixels: [SIMD3<Float>],
        gridWidth: Int,
        gridHeight: Int
    ) -> (foreground: [SIMD3<Float>], background: [SIMD3<Float>]) {
        guard !CVPixelBufferIsPlanar(maskBuffer) else { return ([], []) }

        CVPixelBufferLockBaseAddress(maskBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(maskBuffer, .readOnly) }

        let maskW = CVPixelBufferGetWidth(maskBuffer)
        let maskH = CVPixelBufferGetHeight(maskBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(maskBuffer)
        let pixelFormat = CVPixelBufferGetPixelFormatType(maskBuffer)
        guard maskW >= 2, maskH >= 2,
              gridWidth >= 1, gridHeight >= 1,
              linearPixels.count >= gridWidth * gridHeight,
              let baseAddress = CVPixelBufferGetBaseAddress(maskBuffer) else {
            return ([], [])
        }

        enum SupportedMaskFormat {
            case float32
            case float16
            case uint8
        }

        let format: SupportedMaskFormat
        let elementStride: Int
        switch pixelFormat {
        case kCVPixelFormatType_OneComponent32Float:
            format = .float32
            elementStride = MemoryLayout<Float>.stride
        case kCVPixelFormatType_OneComponent16Half:
            format = .float16
            elementStride = MemoryLayout<Float16>.stride
        case kCVPixelFormatType_OneComponent8:
            format = .uint8
            elementStride = MemoryLayout<UInt8>.stride
        default:
            return ([], [])
        }
        guard bytesPerRow >= maskW * elementStride else { return ([], []) }

        var fgIndices: [Int] = []
        var bgIndices: [Int] = []
        fgIndices.reserveCapacity((gridWidth * gridHeight) / 3)
        bgIndices.reserveCapacity((gridWidth * gridHeight) / 2)

        for row in 0..<gridHeight {
            let my = min(maskH - 1, max(0, Int((Double(row) + 0.5) * Double(maskH) / Double(gridHeight))))
            let rowPtr = baseAddress.advanced(by: my * bytesPerRow)
            for col in 0..<gridWidth {
                let mx = min(maskW - 1, max(0, Int((Double(col) + 0.5) * Double(maskW) / Double(gridWidth))))
                let value: Float
                switch format {
                case .float32:
                    value = rowPtr.loadUnaligned(fromByteOffset: mx * elementStride, as: Float.self)
                case .float16:
                    value = Float(rowPtr.loadUnaligned(fromByteOffset: mx * elementStride, as: Float16.self))
                case .uint8:
                    value = Float(rowPtr.load(fromByteOffset: mx, as: UInt8.self)) / 255.0
                }
                guard value.isFinite else { continue }
                let idx = row * gridWidth + col
                if value >= 0.50 {
                    fgIndices.append(idx)
                } else if value < 0.30 {
                    bgIndices.append(idx)
                }
            }
        }

        let total = max(gridWidth * gridHeight, 1)
        let fgCoverage = Float(fgIndices.count) / Float(total)
        // Reject degenerate full-frame or tiny speck masks.
        guard fgCoverage >= 0.025 && fgCoverage <= 0.88 else {
            return ([], [])
        }

        func gather(_ indices: [Int], maxCount: Int) -> [SIMD3<Float>] {
            guard !indices.isEmpty else { return [] }
            let step = max(1, indices.count / maxCount)
            var out: [SIMD3<Float>] = []
            out.reserveCapacity(min(indices.count, maxCount))
            var i = 0
            while i < indices.count {
                out.append(linearPixels[indices[i]])
                i += step
            }
            return out
        }

        return (
            foreground: gather(fgIndices, maxCount: 4_096),
            background: gather(bgIndices, maxCount: 4_096)
        )
    }

    /// Advanced Mode: runs built-in Apple Vision `VNClassifyImageRequest` (~15 ms on Neural Engine)
    /// to detect high-confidence scene intent (sunset/golden hour, night/stage, snow/ice, indoor room).
    private func classifyScene(in cgImage: CGImage) -> AutoDevelopScenePrior {
        let request = VNClassifyImageRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return AutoDevelopScenePrior()
        }
        guard let observations = request.results else { return AutoDevelopScenePrior() }

        var prior = AutoDevelopScenePrior()
        var matchedLabels: [String] = []
        for obs in observations where obs.confidence >= 0.32 {
            let id = obs.identifier.lowercased()
            if id.contains("sunset") || id.contains("sunrise") || id.contains("dusk")
                || id.contains("twilight") || id.contains("golden_hour") {
                prior.isGoldenHourOrSunset = true
                matchedLabels.append(obs.identifier)
            }
            if id.contains("night") || id.contains("concert") || id.contains("stage")
                || id.contains("theater") || id.contains("firework") || id.contains("neon") {
                prior.isNightOrStage = true
                matchedLabels.append(obs.identifier)
            }
            if id.contains("snow") || id.contains("ice_skating") || id.contains("ice_rink")
                || id.contains("hockey") || id.contains("glacier") || id.contains("ski") {
                prior.isSnowOrIce = true
                matchedLabels.append(obs.identifier)
            }
            if id.contains("indoor") || id.contains("office") || id.contains("hallway")
                || id.contains("corridor") || id.contains("mall") || id.contains("classroom")
                || id.contains("conference") || id.contains("room") {
                prior.isIndoorRoom = true
                matchedLabels.append(obs.identifier)
            }
        }
        prior.labels = Array(matchedLabels.prefix(4))
        return prior
    }

    // MARK: - Core Pure Solver

    /// Solves WB, Tone, and Color sequentially using the exact same math as the Metal edit pipeline.
    func solve(
        from sample: AutoDevelopAnalysisSample,
        existingSettings: CameraRawSettings? = nil,
        options: AutoDevelopDraftOptions = .all
    ) -> AutoDevelopDraftResult {
        var resultSettings = CameraRawSettings()
        var diagnostics = AutoDevelopDiagnostics(
            mode: options.mode,
            detectedFaceCount: sample.detectedFaceCount,
            primaryFaceCount: sample.primaryFaceCount,
            usedSceneClassification: sample.scenePrior.hasAnyPrior,
            usedVLMGuidance: sample.vlmGuidance != nil
        )

        let context = sample.context
        let rawRefTemp = context.usesIncrementalWhiteBalance ? 6_500.0 : context.asShotNeutralTemperature
        let rawRefTint = context.usesIncrementalWhiteBalance ? 0.0 : context.asShotNeutralTint
        let reference = (
            temperature: (rawRefTemp.isFinite && rawRefTemp > 0) ? rawRefTemp : 6_500.0,
            tint: rawRefTint.isFinite ? rawRefTint : 0.0
        )
        let isHDREditMode = (existingSettings?.hdrEditMode ?? 0) == 1
        let existingVibrance = Float(existingSettings?.vibrance ?? 0) / 100.0

        func sanitize(_ pixels: [SIMD3<Float>]) -> [SIMD3<Float>] {
            pixels.map { p in
                (p.x.isFinite && p.y.isFinite && p.z.isFinite) ? p : .zero
            }
        }

        // Subsample scene pixels to ~8k for sub-millisecond iterative tone/color solving.
        let sceneSubset = sanitize(Self.evenlySubsampled(sample.linearPixels, maxCount: 8_192))
        let faceSubset = sanitize(Self.evenlySubsampled(sample.faceSkinPixels, maxCount: 2_048))
        let faceHighlightSubset = sanitize(Self.evenlySubsampled(sample.faceHighlightPixels, maxCount: 2_048))
        let salientSubset = sanitize(Self.evenlySubsampled(sample.salientPixels, maxCount: 2_048))
        let foregroundSubset = sanitize(Self.evenlySubsampled(sample.foregroundPixels, maxCount: 2_048))
        let backgroundSubset = sanitize(Self.evenlySubsampled(sample.backgroundPixels, maxCount: 2_048))

        // ── Stage 1: White Balance ──
        var activeWBMatrix = matrix_identity_float3x3
        var wbHadConflict = false
        var wbHitBoundary = false
        if options.adjustWhiteBalance {
            if let wb = solveAutoWhiteBalance(
                sample: sample,
                facePixels: faceSubset,
                reference: reference
            ) {
                wbHadConflict = wb.hadCueConflict
                wbHitBoundary = wb.hitBoundary
                diagnostics.solvedTemperatureKelvin = wb.temperature
                diagnostics.solvedTint = wb.tint
                applyWhiteBalance(
                    temperatureKelvin: wb.temperature,
                    tint: wb.tint,
                    isIdentitySolution: wb.isIdentity,
                    reference: reference,
                    usesIncrementalWhiteBalance: context.usesIncrementalWhiteBalance,
                    to: &resultSettings
                )
                if wb.isIdentity {
                    activeWBMatrix = matrix_identity_float3x3
                } else if let target = resultSettings.resolvedWhiteBalanceTarget(
                    absoluteDefaultTemperature: reference.temperature,
                    absoluteDefaultTint: reference.tint
                ) {
                    // Re-extract matrix from the exact quantized WB written to `resultSettings`
                    // so Stages 2 and 3 match live Metal rendering.
                    activeWBMatrix = Self.extractWBMatrix(
                        temperature: target.temperature,
                        tint: target.tint,
                        reference: reference
                    )
                } else {
                    activeWBMatrix = matrix_identity_float3x3
                }
            }
        } else if let existing = existingSettings,
                  let target = existing.resolvedWhiteBalanceTarget(
                    absoluteDefaultTemperature: reference.temperature,
                    absoluteDefaultTint: reference.tint
                  ) {
            activeWBMatrix = Self.extractWBMatrix(
                temperature: target.temperature,
                tint: target.tint,
                reference: reference
            )
        }

        let wbScene = Self.applyMatrix(activeWBMatrix, to: sceneSubset)
        let wbFace = Self.applyMatrix(activeWBMatrix, to: faceSubset)
        let wbFaceHighlights = Self.applyMatrix(activeWBMatrix, to: faceHighlightSubset)
        let wbSalient = Self.applyMatrix(activeWBMatrix, to: salientSubset)
        let wbForeground = Self.applyMatrix(activeWBMatrix, to: foregroundSubset)
        let wbBackground = Self.applyMatrix(activeWBMatrix, to: backgroundSubset)

        // Record pre-tone waveform metrics (with SDR tonemap if RAW headroom is present in SDR mode).
        let beforeToneScene = Self.applyOutputTonemapIfNeeded(
            wbScene,
            hasHDRHeadroom: context.sourceHasHDRHeadroom,
            isHDREditMode: isHDREditMode
        )
        let beforeLumas = beforeToneScene.map(Self.sdrLuma)
        diagnostics.blackPointBefore = Self.percentile(beforeLumas, 0.005)
        diagnostics.whitePointBefore = Self.percentile(beforeLumas, 0.995)
        if !wbFace.isEmpty {
            let beforeFaceLumas = Self.applyOutputTonemapIfNeeded(
                wbFace,
                hasHDRHeadroom: context.sourceHasHDRHeadroom,
                isHDREditMode: isHDREditMode
            ).map(Self.sdrLuma)
            diagnostics.faceLumaBefore = Self.percentile(beforeFaceLumas, 0.65)
        }

        // ── Stage 2: Tone & Exposure (includes Contrast, Blacks, Shadows, Highlights, Whites) ──
        var toneState = ToneParameters()
        var toneOutcome: ToneOutcome?
        if options.adjustTone {
            let solvedTone = solveAutoTone(
                scenePixels: wbScene,
                facePixels: options.useFaceDetection ? wbFace : [],
                faceHighlightPixels: options.useFaceDetection ? wbFaceHighlights : [],
                primaryFaceAreaFraction: options.useFaceDetection ? sample.primaryFaceAreaFraction : 0,
                salientPixels: wbSalient,
                foregroundPixels: wbForeground,
                backgroundPixels: wbBackground,
                scenePrior: sample.scenePrior,
                vlmGuidance: sample.vlmGuidance,
                hasHDRHeadroom: context.sourceHasHDRHeadroom,
                isHDREditMode: isHDREditMode
            )
            toneOutcome = solvedTone
            diagnostics.usedFaceExposure = solvedTone.usedFaceExposure
            diagnostics.usedForegroundMask = solvedTone.usedForegroundMask
            diagnostics.usedSaliencyFallback = solvedTone.usedSaliencyFallback
            diagnostics.targetFaceLuma = solvedTone.targetFaceLuma
            diagnostics.faceContainsBrightestHighlight = solvedTone.faceContainsBrightestHighlight
            solvedTone.params.write(to: &resultSettings)
            // Re-read the exact quantized parameters written to `resultSettings` so Stage 3
            // evaluates the exact post-contrast/post-tone image that Metal will render.
            toneState = ToneParameters(from: resultSettings)
        } else if let existing = existingSettings {
            toneState = ToneParameters(from: existing)
        }

        // Evaluate post-tone pixels (matching EditAdjustments.metal tone LUT + highlight desat).
        let postToneScene = Self.applyTone(
            to: wbScene,
            params: toneState,
            hasHDRHeadroom: context.sourceHasHDRHeadroom,
            isHDREditMode: isHDREditMode
        )
        let postToneFace = Self.applyTone(
            to: wbFace,
            params: toneState,
            hasHDRHeadroom: context.sourceHasHDRHeadroom,
            isHDREditMode: isHDREditMode
        )
        let postToneFaceHighlights = Self.applyTone(
            to: wbFaceHighlights,
            params: toneState,
            hasHDRHeadroom: context.sourceHasHDRHeadroom,
            isHDREditMode: isHDREditMode
        )

        let afterToneLumas = Self.applyOutputTonemapIfNeeded(
            postToneScene,
            hasHDRHeadroom: context.sourceHasHDRHeadroom,
            isHDREditMode: isHDREditMode
        ).map(Self.sdrLuma)
        diagnostics.blackPointAfter = Self.percentile(afterToneLumas, 0.005)
        diagnostics.whitePointAfter = Self.percentile(afterToneLumas, 0.995)
        if !postToneFace.isEmpty {
            let afterFaceLumas = Self.applyOutputTonemapIfNeeded(
                postToneFace,
                hasHDRHeadroom: context.sourceHasHDRHeadroom,
                isHDREditMode: isHDREditMode
            ).map(Self.sdrLuma)
            diagnostics.faceLumaAfter = Self.percentile(afterFaceLumas, 0.65)
        }
        if !postToneFaceHighlights.isEmpty {
            let afterHighlightLumas = Self.applyOutputTonemapIfNeeded(
                postToneFaceHighlights,
                hasHDRHeadroom: context.sourceHasHDRHeadroom,
                isHDREditMode: isHDREditMode
            ).map(Self.sdrLuma)
            diagnostics.facePeakAfter = Self.percentile(afterHighlightLumas, 0.99)
        }

        // ── Stage 3: Vibrance & Saturation ──
        let beforeColorDisplay = Self.applyOutputTonemapIfNeeded(
            postToneScene,
            hasHDRHeadroom: context.sourceHasHDRHeadroom,
            isHDREditMode: isHDREditMode
        )
        diagnostics.medianChromaBefore = Self.sceneChromaMetrics(beforeColorDisplay).median

        if options.adjustColor {
            let colorOutcome = solveAutoColor(
                postToneScene: postToneScene,
                postToneFace: options.useFaceDetection ? postToneFace : [],
                existingVibrance: existingVibrance,
                hasHDRHeadroom: context.sourceHasHDRHeadroom,
                isHDREditMode: isHDREditMode
            )
            resultSettings.vibrance = nil
            resultSettings.saturation = colorOutcome.saturation == 0 ? nil : colorOutcome.saturation
            diagnostics.medianChromaAfter = colorOutcome.medianChromaAfter
        } else {
            diagnostics.medianChromaAfter = diagnostics.medianChromaBefore
        }

        // ── Uncertainty / Review Flagging ──
        diagnostics.reviewReasons = Self.evaluateReviewFlags(
            wbHadConflict: wbHadConflict,
            wbHitBoundary: wbHitBoundary,
            toneOutcome: toneOutcome,
            diagnostics: diagnostics,
            afterToneLumas: afterToneLumas,
            vlmGuidance: sample.vlmGuidance
        )

        return AutoDevelopDraftResult(settings: resultSettings, diagnostics: diagnostics)
    }

    private static func evaluateReviewFlags(
        wbHadConflict: Bool,
        wbHitBoundary: Bool,
        toneOutcome: ToneOutcome?,
        diagnostics: AutoDevelopDiagnostics,
        afterToneLumas: [Float],
        vlmGuidance: AutoDevelopVLMGuidance?
    ) -> [String] {
        var reasons: [String] = []

        if wbHadConflict || wbHitBoundary
            || vlmGuidance?.lighting == .mixed
            || vlmGuidance?.lighting == .coloredStage {
            reasons.append(String(localized: "Mixed or strong color lighting — check white balance"))
        }

        if let outcome = toneOutcome {
            if outcome.usedFaceExposure,
               let target = outcome.targetFaceLuma,
               let afterFace = diagnostics.faceLumaAfter,
               abs(afterFace - target) > 0.09 {
                let msg = afterFace < target
                    ? String(localized: "Face still dark at highlight limit — check exposure")
                    : String(localized: "Face bright — check exposure")
                reasons.append(msg)
            }

            if outcome.usedFaceExposure,
               vlmGuidance == nil || vlmGuidance?.skinTone == AutoDevelopVLMGuidance.SkinToneBand.none,
               outcome.melaninWeight >= 0.20 && outcome.melaninWeight <= 0.75,
               let ratio = outcome.faceToSceneRatio,
               ratio < 0.38,
               outcome.initialP95 >= 0.55 {
                reasons.append(String(localized: "Ambiguous subject lighting — verify skin brightness"))
            }

            let sortedAfter = afterToneLumas.sorted()
            let afterP98 = percentileSorted(sortedAfter, 0.98)
            if !outcome.isUnderexposedWithLightFixtures
                && outcome.params.highlights <= -40
                && afterP98 > 0.975
                && outcome.clippedFraction > 0.06 {
                reasons.append(String(localized: "Heavy highlight clipping — verify exposure"))
            }
        }

        if let vlm = vlmGuidance, vlm.unsure {
            let note = vlm.reason?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let note, !note.isEmpty {
                reasons.append(note)
            } else if reasons.isEmpty {
                reasons.append(String(localized: "Tricky lighting or contrast — quick manual check recommended"))
            }
        }

        return reasons
    }

    // MARK: - Stage 1: White Balance Solver

    private struct WhiteBalanceSolution {
        let temperature: Double
        let tint: Double
        let matrix: simd_float3x3
        var isIdentity: Bool = false
        var hadCueConflict: Bool = false
        var hitBoundary: Bool = false
    }

    private func solveAutoWhiteBalance(
        sample: AutoDevelopAnalysisSample,
        facePixels: [SIMD3<Float>],
        reference: (temperature: Double, tint: Double)
    ) -> WhiteBalanceSolution? {
        let brightWhiteMinCoverage: Float = sample.scenePrior.isSnowOrIce ? 0.012 : 0.025

        // Cue A: Near-neutral bright & mid-tone surfaces (excludes clipped and near-black pixels).
        // In Advanced mode with foreground/background segmentation, prefer background neutral
        // surfaces when foreground clothing covers a significant share of the frame.
        let fullNeutralCue = estimateNeutralPatchIlluminant(
            sample.linearPixels,
            brightWhiteMinCoverage: brightWhiteMinCoverage
        )
        let neutralCue: IlluminantCue?
        if sample.backgroundPixels.count >= 120,
           sample.foregroundPixels.count >= 60,
           let bgNeutral = estimateNeutralPatchIlluminant(
            sample.backgroundPixels,
            brightWhiteMinCoverage: brightWhiteMinCoverage
           ) {
            if let full = fullNeutralCue {
                let blended = bgNeutral.illuminant * 0.70 + full.illuminant * 0.30
                neutralCue = IlluminantCue(
                    illuminant: blended,
                    weight: max(bgNeutral.weight, full.weight),
                    hasStrongBrightWhiteAnchor: bgNeutral.hasStrongBrightWhiteAnchor || full.hasStrongBrightWhiteAnchor
                )
            } else {
                neutralCue = bgNeutral
            }
        } else {
            neutralCue = fullNeutralCue
        }

        // Cue B: First-order Gray-Edge (same-sign capped L1 — resistant to large colored areas).
        let edgeCue = estimateGrayEdgeIlluminant(
            pixels: sample.linearPixels,
            width: sample.width,
            height: sample.height
        )

        // Detect strong disagreement between neutral surfaces and edge gradients (typical of mixed lighting).
        var hadCueConflict = false
        if let n = neutralCue, let e = edgeCue, n.weight >= 0.35 {
            let nRB = n.illuminant.x / max(n.illuminant.z, 0.05)
            let eRB = e.illuminant.x / max(e.illuminant.z, 0.05)
            let gDiff = abs(n.illuminant.y - e.illuminant.y)
            if abs(nRB - eRB) > 0.34 || gDiff > 0.14 {
                hadCueConflict = true
            }
        }

        // Blend scene illuminant estimate with confidence weighting.
        var weightedIlluminant = SIMD3<Float>(repeating: 0)
        var totalWeight: Float = 0

        if let neutral = neutralCue {
            weightedIlluminant += neutral.illuminant * neutral.weight
            totalWeight += neutral.weight
        }
        if let edge = edgeCue {
            // When clean neutral surfaces are already present (especially bright whites like ice or
            // white walls), treat Gray-Edge as a gentle secondary cue so strongly colored objects
            // (red seats, banners, textured beige jackets) can't drag white balance off neutral.
            let edgeScale: Float
            if let neutral = neutralCue {
                edgeScale = neutral.hasStrongBrightWhiteAnchor ? 0.25 : 0.45
            } else {
                edgeScale = 1.0
            }
            let effectiveWeight = edge.weight * edgeScale
            weightedIlluminant += edge.illuminant * effectiveWeight
            totalWeight += effectiveWeight
        }

        // Skin-tone representative sample (trimmed median linear RGB of cheek/forehead pixels).
        let skinAnchor = representativeSkinRGB(facePixels)

        // If neither scene cues nor skin anchor give usable signal, keep As Shot.
        guard totalWeight > 0.05 || skinAnchor != nil else { return nil }

        let sceneIlluminant: SIMD3<Float>?
        if totalWeight > 0.05 {
            let raw = weightedIlluminant / totalWeight
            let m = max((raw.x + raw.y + raw.z) / 3.0, 1e-5)
            sceneIlluminant = raw / m
        } else {
            sceneIlluminant = nil
        }

        // Search around the current as-shot reference within conservative editorial bounds so
        // warm golden-hour, cream clothing, or colored stage scenes are corrected gently without
        // wild swings away from the camera's As Shot white balance.
        let refTemp = min(max(reference.temperature, 2_500), 25_000)
        let refTint = min(max(reference.tint, -120), 120)
        let logRef = log(refTemp)
        let logSpanMax = 0.38 // ~±46% Kelvin factor around as-shot (covers real tungsten/shade casts safely)
        let minLogT = max(log(2_500.0), logRef - logSpanMax)
        let maxLogT = min(log(25_000.0), logRef + logSpanMax)
        let tintSpanMax = 35.0
        let minTint = max(-120.0, refTint - tintSpanMax)
        let maxTint = min(120.0, refTint + tintSpanMax)

        let sceneWeight: Float = sceneIlluminant != nil ? min(totalWeight, 1.0) : 0
        let skinWeight: Float = skinAnchor != nil ? 0.55 : 0
        // Gentle regularization toward As Shot so flat/ambiguous scenes stay stable while
        // genuine multi-cue casts reach neutral cleanly before `dampFactor` applies editorial damping.
        let priorWeight: Float = 0.015

        func cost(_ temp: Double, _ tint: Double) -> Float {
            let m = Self.extractWBMatrix(temperature: temp, tint: tint, reference: reference)
            var total: Float = 0

            if let ill = sceneIlluminant, sceneWeight > 0 {
                let o = m * ill
                let mean = (o.x + o.y + o.z) / 3.0
                guard mean > 1e-5 else { return .greatestFiniteMagnitude }
                let dr = (o.x - mean) / mean
                let dg = (o.y - mean) / mean
                let db = (o.z - mean) / mean
                total += sceneWeight * (dr * dr + dg * dg + db * db)
            }

            if let skin = skinAnchor, skinWeight > 0 {
                let adapted = m * skin
                let maxC = max(adapted.x, max(adapted.y, adapted.z))
                guard maxC > 1e-5 else { return .greatestFiniteMagnitude }
                // Normalize skin brightness to ~0.42 linear (~68% sRGB) so the vectorscope
                // skin-line angle check is invariant to under/over-exposure before Stage 2.
                let normalized = adapted * (0.42 / maxC)
                let cbcr = Self.vectorscopeCbCr(normalized)
                // Projection along and perpendicular to the BT.709 skin-tone line (2.146 rad).
                let proj = cbcr.x * Self.skinDirCos + cbcr.y * Self.skinDirSin
                let perp = -cbcr.x * Self.skinDirSin + cbcr.y * Self.skinDirCos
                // Penalize deviation off the skin-tone line, and heavily penalize flipping cold/cyan.
                let coldPenalty: Float = proj < 0.035 ? (0.035 - proj) * 4.0 : 0
                let overWarmPenalty: Float = proj > 0.20 ? (proj - 0.20) * 1.5 : 0
                total += skinWeight * (perp * perp * 12.0 + coldPenalty * coldPenalty + overWarmPenalty * overWarmPenalty)
            }

            let dLogT = Float((log(temp) - logRef) / logSpanMax)
            let dTint = Float((tint - refTint) / tintSpanMax)
            total += priorWeight * (dLogT * dLogT + dTint * dTint)
            return total
        }

        // Coarse-to-fine grid search (fast & immune to local noise).
        var bestTemp = refTemp
        var bestTint = refTint
        var loLogT = minLogT
        var hiLogT = maxLogT
        var loTint = minTint
        var hiTint = maxTint

        let passes: [(tSteps: Int, nSteps: Int)] = [(8, 8), (6, 6), (4, 4)]
        for pass in passes {
            var bestCost = Float.greatestFiniteMagnitude
            for i in 0...pass.tSteps {
                let temp = exp(loLogT + (hiLogT - loLogT) * Double(i) / Double(pass.tSteps))
                for j in 0...pass.nSteps {
                    let tint = loTint + (hiTint - loTint) * Double(j) / Double(pass.nSteps)
                    let c = cost(temp, tint)
                    if c < bestCost {
                        bestCost = c
                        bestTemp = temp
                        bestTint = tint
                    }
                }
            }
            let tStep = (hiLogT - loLogT) / Double(pass.tSteps)
            let nStep = (hiTint - loTint) / Double(pass.nSteps)
            loLogT = max(minLogT, log(bestTemp) - tStep)
            hiLogT = min(maxLogT, log(bestTemp) + tStep)
            loTint = max(minTint, bestTint - nStep)
            hiTint = min(maxTint, bestTint + nStep)
        }

        // Damp toward As Shot for natural editorial feel. Preserve intentional warm golden-hour
        // or colored stage lighting when detected by Vision Scene Classification or VLM guidance.
        var dampFactor = 0.72
        let preserveWarmAmbiance = sample.scenePrior.isGoldenHourOrSunset
            || sample.vlmGuidance?.lighting == .warmGolden
        let preserveStageLighting = sample.scenePrior.isNightOrStage
            || sample.vlmGuidance?.lighting == .coloredStage
        if preserveStageLighting {
            dampFactor = 0.30
        } else if preserveWarmAmbiance && bestTemp < refTemp {
            dampFactor = 0.35
        }

        var dampedLogTemp = logRef + (log(bestTemp) - logRef) * dampFactor
        if let wbHint = sample.vlmGuidance?.wbHint {
            switch wbHint {
            case .warmer: dampedLogTemp = min(maxLogT, dampedLogTemp + 0.065)
            case .cooler: dampedLogTemp = max(minLogT, dampedLogTemp - 0.065)
            case .neutral: break
            }
        }
        let dampedTemp = exp(dampedLogTemp)
        var dampedTint = refTint + (bestTint - refTint) * dampFactor

        // Step 1B: Face-guided vectorscope skin-tone Tint refinement.
        // Cameras and arena/indoor LED lighting frequently introduce a slight green tint on skin
        // that neutral-scene cues and prior damping under-correct. When a primary face is present
        // (and not in intentional colored stage lighting), refine Tint so the face's skin hue lands
        // inside the natural target corridor around the BT.709 vectorscope skin-tone line (123°).
        var appliedFaceSkinTintRefinement = false
        if let skin = skinAnchor, !preserveStageLighting {
            let baseMatrix = Self.extractWBMatrix(temperature: dampedTemp, tint: dampedTint, reference: reference)
            if let skinMetric = Self.vectorscopeSkinAngleOffset(for: baseMatrix * skin),
               skinMetric.chromaRadius >= 0.015,
               skinMetric.angleOffset > -1.45 && skinMetric.angleOffset < 2.2 {
                let needsGreenCorrection = skinMetric.angleOffset > Self.skinCorridorMaxGreenOffset
                let needsMagentaCorrection = skinMetric.angleOffset < Self.skinCorridorMaxMagentaOffset
                if needsGreenCorrection || needsMagentaCorrection {
                    let targetOffset = needsGreenCorrection
                        ? Self.skinCorridorGreenTargetOffset
                        : Self.skinCorridorMagentaTargetOffset
                    let tintLow = needsGreenCorrection
                        ? dampedTint
                        : max(minTint, refTint - 20.0)
                    let tintHigh = needsGreenCorrection
                        ? min(maxTint, refTint + 24.0)
                        : dampedTint
                    if tintHigh > tintLow + 0.5 {
                        let refinedTint = binarySearch(
                            low: tintLow,
                            high: tintHigh,
                            iterations: 10,
                            fallback: dampedTint
                        ) { candidateTint in
                            let m = Self.extractWBMatrix(temperature: dampedTemp, tint: candidateTint, reference: reference)
                            // Guard verified neutral surfaces from swinging visibly purple or green.
                            if let ill = sceneIlluminant, sceneWeight >= 0.45 {
                                let o = m * ill
                                let mean = (o.x + o.y + o.z) / 3.0
                                if mean > 1e-5 {
                                    let dgRel = (o.y - mean) / mean
                                    if needsGreenCorrection && dgRel < -0.12 { return .infinity }
                                    if needsMagentaCorrection && dgRel > 0.08 { return -.infinity }
                                }
                            }
                            guard let metric = Self.vectorscopeSkinAngleOffset(for: m * skin) else {
                                return needsGreenCorrection ? .infinity : -.infinity
                            }
                            // Increasing tint (more magenta) decreases angleOffset (rotates clockwise
                            // from yellow-green toward the 123° skin line), so error(tint) is monotone
                            // increasing with (targetOffset - angleOffset).
                            return targetOffset - metric.angleOffset
                        }
                        if abs(refinedTint - dampedTint) >= 1.0 {
                            dampedTint = refinedTint
                            appliedFaceSkinTintRefinement = true
                        }
                    }
                }
            }
        }

        let hitBoundary = abs(log(bestTemp) - logRef) >= logSpanMax * 0.94
            || abs(dampedTint - refTint) >= tintSpanMax * 0.94

        let relTempDelta = abs(log(dampedTemp) - logRef)
        let absTintDelta = abs(dampedTint - refTint)
        let minTintDeadzone = appliedFaceSkinTintRefinement ? 1.5 : 2.2
        if relTempDelta < 0.022 && absTintDelta < minTintDeadzone {
            return WhiteBalanceSolution(
                temperature: reference.temperature,
                tint: reference.tint,
                matrix: matrix_identity_float3x3,
                isIdentity: true,
                hadCueConflict: hadCueConflict,
                hitBoundary: false
            )
        }

        let matrix = Self.extractWBMatrix(temperature: dampedTemp, tint: dampedTint, reference: reference)
        return WhiteBalanceSolution(
            temperature: dampedTemp,
            tint: dampedTint,
            matrix: matrix,
            hadCueConflict: hadCueConflict,
            hitBoundary: hitBoundary
        )
    }

    private struct IlluminantCue {
        let illuminant: SIMD3<Float>
        let weight: Float
        var hasStrongBrightWhiteAnchor: Bool = false
    }

    private func estimateNeutralPatchIlluminant(
        _ pixels: [SIMD3<Float>],
        brightWhiteMinCoverage: Float = 0.025
    ) -> IlluminantCue? {
        var sum = SIMD3<Float>(repeating: 0)
        var weightSum: Float = 0
        var count = 0

        // Track genuinely bright near-white surfaces (e.g. white walls, snow, hockey ice, white
        // shirts) up to 0.97 linear. Under already-balanced lighting these stay near-neutral while
        // cream/beige clothing or warm walls have larger chroma spread; under a genuine strong
        // illuminant cast no bright pixels remain within 0.16 spread, so the broader pass leads.
        var brightSum = SIMD3<Float>(repeating: 0)
        var brightWeightSum: Float = 0
        var brightCount = 0

        for p in pixels {
            let maxC = max(p.x, max(p.y, p.z))
            let minC = min(p.x, min(p.y, p.z))
            // Ignore clipped highlights and dark noisy shadows, but keep clean bright whites (< 0.97).
            guard minC > 0.025, maxC > 0.08, maxC < 0.97 else { continue }
            let mean = (p.x + p.y + p.z) / 3.0
            let relSpread = (maxC - minC) / mean
            if relSpread < 0.36 {
                let neutrality = max(0, 1.0 - relSpread / 0.36)
                let brightness = min(maxC / 0.80, 1.0)
                // Cubic neutrality weighting lets truly neutral whites/grays outvote cream/beige objects.
                let w = neutrality * neutrality * neutrality * (0.30 + 0.70 * brightness)
                sum += (p / mean) * w
                weightSum += w
                count += 1
            }
            if maxC >= 0.45 && relSpread < 0.16 {
                let neutrality = max(0, 1.0 - relSpread / 0.16)
                let w = neutrality * neutrality * min(maxC, 1.0)
                brightSum += (p / mean) * w
                brightWeightSum += w
                brightCount += 1
            }
        }

        guard count >= 24, weightSum > 1e-4 else { return nil }
        let broadIlluminant = sum / weightSum
        let brightCoverage = Float(brightCount) / Float(max(pixels.count, 1))
        let hasBrightWhiteAnchor = brightCoverage >= brightWhiteMinCoverage && brightWeightSum > 1e-4
        let illuminant: SIMD3<Float>
        if hasBrightWhiteAnchor {
            let brightIlluminant = brightSum / brightWeightSum
            illuminant = brightIlluminant * 0.72 + broadIlluminant * 0.28
        } else {
            illuminant = broadIlluminant
        }

        let coverage = Float(count) / Float(max(pixels.count, 1))
        let confidence = min(coverage / 0.015, 1.0) * 0.80
        return IlluminantCue(
            illuminant: illuminant,
            weight: confidence,
            hasStrongBrightWhiteAnchor: hasBrightWhiteAnchor
        )
    }

    private func estimateGrayEdgeIlluminant(
        pixels: [SIMD3<Float>],
        width: Int,
        height: Int
    ) -> IlluminantCue? {
        guard width >= 3, height >= 3, pixels.count == width * height else { return nil }
        // Same-sign L1 luminance edges with per-edge magnitude capping:
        // Under any real illuminant cast, achromatic edges step all three RGB channels in the
        // same direction, whereas saturated pigment boundaries (red/blue banners, pink clothing,
        // colored seats) often step channels in opposite directions. Using capped L1 instead of
        // L2-squared prevents a few intense colored specular edges from hijacking the tint.
        var sum = SIMD3<Float>(repeating: 0)
        var edgeCount = 0

        for y in 0..<(height - 1) {
            let rowStart = y * width
            let nextRowStart = (y + 1) * width
            for x in 0..<(width - 1) {
                let p = pixels[rowStart + x]
                let px = pixels[rowStart + x + 1]
                let py = pixels[nextRowStart + x]
                let peak = max(
                    max(p.x, max(p.y, p.z)),
                    max(max(px.x, max(px.y, px.z)), max(py.x, max(py.y, py.z)))
                )
                let floorVal = min(
                    min(p.x, min(p.y, p.z)),
                    min(min(px.x, min(px.y, px.z)), min(py.x, min(py.y, py.z)))
                )
                guard peak < 0.96, floorVal > 0.01 else { continue }
                var g = SIMD3<Float>(repeating: 0)
                let dx = px - p
                if (dx.x > 0 && dx.y > 0 && dx.z > 0) || (dx.x < 0 && dx.y < 0 && dx.z < 0) {
                    g += abs(dx)
                }
                let dy = py - p
                if (dy.x > 0 && dy.y > 0 && dy.z > 0) || (dy.x < 0 && dy.y < 0 && dy.z < 0) {
                    g += abs(dy)
                }
                let mag = g.x + g.y + g.z
                guard mag > 0.03 else { continue }
                let capScale = min(mag, 0.25) / mag
                sum += g * capScale
                edgeCount += 1
            }
        }

        guard edgeCount >= 40 else { return nil }
        let mean = (sum.x + sum.y + sum.z) / 3.0
        guard mean > 1e-5 else { return nil }
        let normalized = sum / mean
        // Reject extreme degenerate color edges (e.g. solid monochrome graphic).
        let spread = max(normalized.x, max(normalized.y, normalized.z)) - min(normalized.x, min(normalized.y, normalized.z))
        guard spread < 0.65 else { return nil }
        return IlluminantCue(illuminant: normalized, weight: 0.45)
    }

    private func representativeSkinRGB(_ facePixels: [SIMD3<Float>]) -> SIMD3<Float>? {
        // Keep mid-lit, non-clipped skin samples to avoid beard shadows and specular forehead highlights.
        var valid: [(rgb: SIMD3<Float>, luma: Float)] = []
        valid.reserveCapacity(facePixels.count)
        for p in facePixels {
            let minC = min(p.x, min(p.y, p.z))
            let maxC = max(p.x, max(p.y, p.z))
            guard minC > 0.005, maxC < 0.95 else { continue }
            let y = 0.2126 * p.x + 0.7152 * p.y + 0.0722 * p.z
            valid.append((p, y))
        }
        guard valid.count >= 8 else { return nil }
        valid.sort { $0.luma < $1.luma }

        // Trimmed lit-midtone slice (35%–75%) represents clean skin reflectance.
        let lo = Int(Float(valid.count) * 0.35)
        let hi = max(lo + 1, Int(Float(valid.count) * 0.75))
        var rs: [Float] = []
        var gs: [Float] = []
        var bs: [Float] = []
        for i in lo..<hi {
            rs.append(valid[i].rgb.x)
            gs.append(valid[i].rgb.y)
            bs.append(valid[i].rgb.z)
        }
        let r = Self.percentile(rs, 0.5)
        let g = Self.percentile(gs, 0.5)
        let b = Self.percentile(bs, 0.5)
        guard max(r, max(g, b)) > 1e-4 else { return nil }
        return SIMD3<Float>(r, g, b)
    }

    private func applyWhiteBalance(
        temperatureKelvin: Double,
        tint: Double,
        isIdentitySolution: Bool = false,
        reference: (temperature: Double, tint: Double),
        usesIncrementalWhiteBalance: Bool,
        to settings: inout CameraRawSettings
    ) {
        let isIdentity = isIdentitySolution
            || (abs(temperatureKelvin - reference.temperature) < 20
                && abs(tint - reference.tint) < 1.0)
        if isIdentity {
            settings.whiteBalance = usesIncrementalWhiteBalance ? nil : "As Shot"
            settings.temperature = nil
            settings.tint = nil
            settings.incrementalTemperature = nil
            settings.incrementalTint = nil
            return
        }

        settings.whiteBalance = "Custom"
        let clampedTint = min(max(tint, -150), 150)
        if usesIncrementalWhiteBalance {
            let increment = (temperatureKelvin - 6_500.0) * (150.0 / 5_000.0)
            let roundedTemp = Int(min(max(increment, -135), 100).rounded())
            let roundedTint = Int(clampedTint.rounded())
            settings.incrementalTemperature = roundedTemp == 0 ? nil : roundedTemp
            settings.incrementalTint = roundedTint == 0 ? nil : roundedTint
            if settings.incrementalTemperature == nil && settings.incrementalTint == nil {
                settings.whiteBalance = nil
            }
        } else {
            let clampedTemp = min(max(temperatureKelvin, 2_000), 50_000)
            settings.temperature = Int(clampedTemp.rounded())
            settings.tint = Int(clampedTint.rounded())
        }
    }

    // MARK: - Stage 2: Tone & Exposure Solver

    private struct ToneParameters: Equatable {
        var exposure: Double = 0
        var contrast: Int = 0
        var highlights: Int = 0
        var shadows: Int = 0
        var whites: Int = 0
        var blacks: Int = 0

        init() {}

        init(from settings: CameraRawSettings) {
            exposure = settings.exposure2012 ?? 0
            contrast = settings.contrast2012 ?? 0
            highlights = settings.highlights2012 ?? 0
            shadows = settings.shadows2012 ?? 0
            whites = settings.whites2012 ?? 0
            blacks = settings.blacks2012 ?? 0
        }

        func toCameraRawSettings(hasHDRHeadroom: Bool, isHDREditMode: Bool) -> CameraRawSettings {
            var s = CameraRawSettings()
            s.exposure2012 = abs(exposure) < 0.005 ? nil : exposure
            s.contrast2012 = contrast == 0 ? nil : contrast
            s.highlights2012 = highlights == 0 ? nil : highlights
            s.shadows2012 = shadows == 0 ? nil : shadows
            s.whites2012 = whites == 0 ? nil : whites
            s.blacks2012 = blacks == 0 ? nil : blacks
            s.sourceHasHDRHeadroom = hasHDRHeadroom ? true : nil
            s.hdrEditMode = isHDREditMode ? 1 : nil
            return s
        }

        func write(to settings: inout CameraRawSettings) {
            let roundedEV = (exposure * 20.0).rounded() / 20.0 // 0.05 EV increments
            settings.exposure2012 = abs(roundedEV) < 0.025 ? nil : roundedEV
            settings.contrast2012 = contrast == 0 ? nil : contrast
            settings.highlights2012 = highlights == 0 ? nil : highlights
            settings.shadows2012 = shadows == 0 ? nil : shadows
            settings.whites2012 = whites == 0 ? nil : whites
            settings.blacks2012 = blacks == 0 ? nil : blacks
        }
    }

    private struct ToneOutcome {
        let params: ToneParameters
        let usedFaceExposure: Bool
        let usedForegroundMask: Bool
        let usedSaliencyFallback: Bool
        let targetFaceLuma: Float?
        let faceContainsBrightestHighlight: Bool
        let melaninWeight: Float
        let faceToSceneRatio: Float?
        let initialP95: Float
        let clippedFraction: Float
        let isUnderexposedWithLightFixtures: Bool
    }

    private struct LumaStats {
        let p005: Float
        let p01: Float
        let p05: Float
        let p15: Float
        let p50: Float
        let p85: Float
        let p90: Float
        let p95: Float
        let p98: Float
        let p99: Float
        let p995: Float
        let faceLitLuma: Float?
        let facePeakP95: Float?
        let facePeakP99: Float?
        let subjectMidLuma: Float?
        let subjectPeakP95: Float?
    }

    private func solveAutoTone(
        scenePixels: [SIMD3<Float>],
        facePixels: [SIMD3<Float>],
        faceHighlightPixels: [SIMD3<Float>],
        primaryFaceAreaFraction: Float = 0,
        salientPixels: [SIMD3<Float>],
        foregroundPixels: [SIMD3<Float>] = [],
        backgroundPixels: [SIMD3<Float>] = [],
        scenePrior: AutoDevelopScenePrior = AutoDevelopScenePrior(),
        vlmGuidance: AutoDevelopVLMGuidance? = nil,
        hasHDRHeadroom: Bool,
        isHDREditMode: Bool = false
    ) -> ToneOutcome {
        var params = ToneParameters()
        let useFace = facePixels.count >= 6
        let highlightSamples = faceHighlightPixels.count >= 6 ? faceHighlightPixels : facePixels
        let useFaceHighlights = useFace && highlightSamples.count >= 6
        let useForeground = !useFace && foregroundPixels.count >= 24
        let useSaliency = !useFace && !useForeground && salientPixels.count >= 16
        let subjectSamples = useForeground ? foregroundPixels : (useSaliency ? salientPixels : [])
        let useSubject = useForeground || useSaliency

        let clippedFraction: Float = {
            guard !scenePixels.isEmpty else { return 0 }
            let clipped = scenePixels.reduce(0) { acc, p in
                acc + (max(p.x, max(p.y, p.z)) >= 0.985 ? 1 : 0)
            }
            return Float(clipped) / Float(scenePixels.count)
        }()

        func measure(_ p: ToneParameters) -> LumaStats {
            let settings = p.toCameraRawSettings(hasHDRHeadroom: hasHDRHeadroom, isHDREditMode: isHDREditMode)
            let isIdentityLUT = ToneCurveGenerator.isIdentity(settings: settings)
            let lut = isIdentityLUT ? [] : ToneCurveGenerator.generateLUT(
                settings: settings,
                includeOutputToneMap: false
            )
            let positiveEV = max(Float(settings.exposure2012 ?? 0), 0)
            let sceneLumas = Self.evalSDRLumas(
                scenePixels,
                lut: lut,
                isIdentityLUT: isIdentityLUT,
                hasHDRHeadroom: hasHDRHeadroom,
                isHDREditMode: isHDREditMode,
                positiveEV: positiveEV
            )
            let faceLit: Float? = useFace
                ? Self.percentile(Self.evalSDRLumas(facePixels, lut: lut, isIdentityLUT: isIdentityLUT, hasHDRHeadroom: hasHDRHeadroom, isHDREditMode: isHDREditMode, positiveEV: positiveEV), 0.65)
                : nil
            let facePeak95: Float?
            let facePeak99: Float?
            if useFaceHighlights {
                let hlSorted = Self.evalSDRLumas(highlightSamples, lut: lut, isIdentityLUT: isIdentityLUT, hasHDRHeadroom: hasHDRHeadroom, isHDREditMode: isHDREditMode, positiveEV: positiveEV).sorted()
                facePeak95 = Self.percentileSorted(hlSorted, 0.95)
                facePeak99 = Self.percentileSorted(hlSorted, 0.99)
            } else {
                facePeak95 = nil
                facePeak99 = nil
            }
            let subjMid: Float?
            let subjPeak95: Float?
            if useSubject {
                let subjSorted = Self.evalSDRLumas(subjectSamples, lut: lut, isIdentityLUT: isIdentityLUT, hasHDRHeadroom: hasHDRHeadroom, isHDREditMode: isHDREditMode, positiveEV: positiveEV).sorted()
                subjMid = Self.percentileSorted(subjSorted, 0.50)
                subjPeak95 = Self.percentileSorted(subjSorted, 0.95)
            } else {
                subjMid = nil
                subjPeak95 = nil
            }
            let sorted = sceneLumas.sorted()
            return LumaStats(
                p005: Self.percentileSorted(sorted, 0.005),
                p01: Self.percentileSorted(sorted, 0.01),
                p05: Self.percentileSorted(sorted, 0.05),
                p15: Self.percentileSorted(sorted, 0.15),
                p50: Self.percentileSorted(sorted, 0.50),
                p85: Self.percentileSorted(sorted, 0.85),
                p90: Self.percentileSorted(sorted, 0.90),
                p95: Self.percentileSorted(sorted, 0.95),
                p98: Self.percentileSorted(sorted, 0.98),
                p99: Self.percentileSorted(sorted, 0.99),
                p995: Self.percentileSorted(sorted, 0.995),
                faceLitLuma: faceLit,
                facePeakP95: facePeak95,
                facePeakP99: facePeak99,
                subjectMidLuma: subjMid,
                subjectPeakP95: subjPeak95
            )
        }

        let initial = measure(params)

        // Detect when the brightest part of the image sits inside the face (e.g. key-lit forehead
        // or cheekbone specular in an interview/studio portrait). In that case, protect skin texture
        // by capping the white point at <= 95% instead of driving forehead highlights toward clipping.
        let faceContainsBrightest: Bool = {
            guard let peak99 = initial.facePeakP99 else { return false }
            return peak99 >= initial.p995 - 0.05
        }()

        // Safe skin highlight ceilings (applied whenever faces are present, and stricter on peak
        // white target when the face itself is the brightest element in the frame).
        let maxFacePeakP99: Float = 0.94  // <= 95% SDR hard ceiling on forehead/cheek hotspots
        let maxFacePeakP95: Float = 0.88  // keeps broader forehead/sunlit-profile highlight textured

        func faceHighlightsTooHot(_ s: LumaStats) -> Bool {
            if let p99 = s.facePeakP99, p99 > maxFacePeakP99 { return true }
            if let p95 = s.facePeakP95, p95 > maxFacePeakP95 { return true }
            return false
        }

        // Compute post-WB melanin optical cue from face skin pixels.
        // Eumelanin absorbs short-wavelength blue light strongly relative to green (raising
        // linear G/B >= 1.45 and R/B >= 3.8), whereas hemoglobin/pinkness in shadowed light skin
        // raises R/G without lifting G/B above ~1.35. Evaluated strictly AFTER Stage 1 WB so
        // illuminant color temperature is already removed.
        let opticalMelaninWeight: Float = {
            guard useFace else { return 0 }
            var gbs: [Float] = []
            var rbs: [Float] = []
            gbs.reserveCapacity(facePixels.count)
            rbs.reserveCapacity(facePixels.count)
            for p in facePixels {
                guard p.x > 0.01 && p.y > 0.01 && p.z > 0.005 else { continue }
                guard max(p.x, max(p.y, p.z)) < 0.90 else { continue }
                gbs.append(p.y / p.z)
                rbs.append(p.x / p.z)
            }
            guard gbs.count >= 6 else { return 0 }
            let medGB = Self.percentile(gbs, 0.50)
            let medRB = Self.percentile(rbs, 0.50)
            let gbScore = min(max((medGB - 1.38) / (1.56 - 1.38), 0), 1)
            let rbScore = min(max((medRB - 3.50) / (4.15 - 3.50), 0), 1)
            return min(gbScore, rbScore)
        }()

        // When Advanced Mode has VLM semantic skin-tone guidance, use it to disambiguate
        // deep melanin skin vs shadowed light skin cleanly.
        let melaninWeight: Float = {
            guard let vlmSkin = vlmGuidance?.skinTone, vlmSkin != .none else { return opticalMelaninWeight }
            switch vlmSkin {
            case .deep: return max(opticalMelaninWeight, 0.80)
            case .medium: return min(max(opticalMelaninWeight, 0.25), 0.55)
            case .light: return min(opticalMelaninWeight, 0.08)
            case .none: return opticalMelaninWeight
            }
        }()

        let exposureHintDelta: Float = {
            switch vlmGuidance?.exposureHint {
            case .brighter: return 0.04
            case .darker: return -0.04
            default: return 0
            }
        }()

        // Determine scene-aware target face luma combining the exposure-invariant skin-to-wall
        // ratio AND the post-WB melanin optical cue:
        // - Light/medium skin in front of a bright white wall (`melaninWeight == 0`) keeps its
        //   full ~64–65% target instead of being darkened by the wall behind them.
        // - Melanin-rich darker skin (`melaninWeight > 0` with low skin-to-wall ratio) smoothly
        //   scales its target into the ~45–56% SDR band so skin stays rich and natural.
        let targetFaceLuma: Float?
        var computedFaceToSceneRatio: Float?
        if let faceBefore = initial.faceLitLuma {
            let faceLin = Self.srgbToLinear(faceBefore)
            let scene95Lin = max(Self.srgbToLinear(initial.p95), 0.02)
            let faceToSceneRatio = faceLin / scene95Lin
            computedFaceToSceneRatio = faceToSceneRatio

            let baseTarget: Float
            if melaninWeight > 0.05 && faceToSceneRatio < 0.42 && initial.p95 >= 0.45 {
                let ratioT = min(max((faceToSceneRatio - 0.18) / (0.42 - 0.18), 0), 1)
                let darkSkinTarget: Float = 0.42 + 0.23 * ratioT
                let blended = 0.65 * (1.0 - melaninWeight) + darkSkinTarget * melaninWeight
                let finalTarget: Float = (hasHDRHeadroom && initial.p95 >= 0.88)
                    ? max(blended, 0.48)
                    : blended
                baseTarget = min(max(finalTarget, min(faceBefore, 0.64)), 0.65)
            } else if faceBefore >= 0.42 && faceBefore <= 0.64 && initial.p90 >= 0.72 {
                let sceneFactor = min(max((initial.p90 - 0.72) / 0.22, 0), 1)
                let blend = 0.52 - 0.22 * sceneFactor
                let blended = faceBefore + (0.64 - faceBefore) * blend
                baseTarget = min(max(blended, 0.54), 0.64)
            } else {
                baseTarget = 0.65
            }
            targetFaceLuma = min(max(baseTarget + exposureHintDelta, 0.42), 0.69)
        } else {
            targetFaceLuma = nil
        }

        // Low-key / night scene detection (avoid stretching genuinely dark night photos into gray).
        let sceneIsIntentionalLowKey = vlmGuidance?.lighting == .lowKey
            || (scenePrior.isNightOrStage && !scenePrior.isIndoorRoom && initial.p50 < 0.22)
        let isLowKeyScene = !useFace && (
            (initial.p90 < 0.38 && initial.p995 < 0.58 && initial.p50 < 0.20)
                || sceneIsIntentionalLowKey
        )

        // Underexposed indoor scenes with small bright/already-clipped ceiling lights or spotlights
        // (e.g. dark newsroom with 2% overhead LED panels or dark mall with ceiling downlights):
        // 90%+ of the scene is dark (`p50 < 0.22`, `p85 < 0.36`, `p95 < 0.58`), yet isolated light
        // fixtures sit at `p995 >= 0.78`. Distinct from well-lit stage spotlights (`p50 >= 0.25`)
        // and dark-background sunlit subjects (`subjectPeakP95 >= 0.84` / `p95 >= 0.65`).
        let isUnderexposedWithLightFixtures = !useFace
            && !isLowKeyScene
            && initial.p50 < (scenePrior.isIndoorRoom ? 0.25 : 0.22)
            && initial.p85 < 0.36
            && initial.p90 < 0.45
            && initial.p95 < 0.58
            && initial.p995 >= 0.78
            && (initial.subjectPeakP95 ?? 0) < 0.82

        // Backlit foreground subject (Advanced mode foreground vs background mask).
        let isBacklitForegroundSubject: Bool = {
            guard useForeground, backgroundPixels.count >= 24, let subjMid = initial.subjectMidLuma else { return false }
            let bgLumas = Self.applyOutputTonemapIfNeeded(backgroundPixels, hasHDRHeadroom: hasHDRHeadroom, isHDREditMode: isHDREditMode)
                .map(Self.sdrLuma)
            let bgP85 = Self.percentile(bgLumas, 0.85)
            return subjMid < 0.32 && bgP85 > 0.72
        }()

        // Prominent portrait face coverage: Vision's bounding box covers the face only
        // (excluding hair/neck/shoulders), so ~4–6% is head-and-shoulders and >= 10% is a close-up.
        // When a face fills a large portion of the frame, it becomes the primary exposure factor
        // rather than letting small/moderate bright background lights or screens hold the face dark.
        let faceProminence: Float = useFace
            ? min(max((primaryFaceAreaFraction - 0.04) / 0.06, 0), 1)
            : 0
        let faceIsPrimarySubject = faceProminence >= 0.35 // >= ~6% face bounding-box area
        let faceHasIsolatedBackgroundLights = useFace
            && !faceContainsBrightest
            && initial.p95 < 0.58
            && initial.p995 >= 0.78

        // Clean editorial slider budgets:
        // - Primary shaping is done via Exposure and Contrast.
        // - Highlights & Shadows stay within ±40.
        // - Whites stay within ±10; Blacks stay within ±15 to anchor hazy/lifted shadow floors cleanly.
        let maxHighlightAdj: Double = 40
        let maxShadowAdj: Double = 40
        let maxWhiteAdj: Double = 10
        let maxBlackAdj: Double = 15

        // ── Step 2A: Global Exposure (primary brightness / face anchor) ──
        // Allow bright white gallery walls to reach ~95.0% when lifting underexposed light skin
        // (matching the deferred post-layer positive-EV highlight shoulder), while keeping a
        // tighter ~89% wall ceiling for melanin-rich darker skin.
        // When a prominent face dominates the frame (or isolated ceiling lights sit in a dark room),
        // prioritize exposing the face cleanly while always protecting the face's own highlights.
        let baseMaxHighlightP95: Float = hasHDRHeadroom ? 0.992 : (0.950 - 0.060 * melaninWeight)
        let maxHighlightP95: Float = (melaninWeight < 0.25 && faceProminence > 0)
            ? baseMaxHighlightP95 + (0.985 - baseMaxHighlightP95) * faceProminence
            : baseMaxHighlightP95
        let maxHighlightP98: Float = hasHDRHeadroom ? 0.995 : 0.975
        let maxHighlightP99: Float = hasHDRHeadroom ? 0.998 : 0.965
        let enforceBackgroundPeakGuard = !(faceIsPrimarySubject || faceHasIsolatedBackgroundLights)
        let enforceBackgroundP95Guard = !(faceProminence >= 0.85 && melaninWeight < 0.25)
        let maxFaceEV: Double = (faceIsPrimarySubject || faceHasIsolatedBackgroundLights)
            ? (hasHDRHeadroom ? 2.60 : 2.35)
            : 1.35

        func faceExposureBlockedByBackground(_ s: LumaStats) -> Bool {
            if enforceBackgroundP95Guard && s.p95 > maxHighlightP95 { return true }
            if enforceBackgroundPeakGuard && (s.p98 > maxHighlightP98 || s.p99 > maxHighlightP99) { return true }
            return false
        }

        if let targetFace = targetFaceLuma {
            let solvedEV = binarySearch(low: -1.5, high: maxFaceEV, iterations: 12, fallback: 0) { ev in
                var trial = params
                trial.exposure = ev
                let s = measure(trial)
                guard let f = s.faceLitLuma else { return 0 }
                // Always protect sunlit side-profile faces and forehead hotspots; also guard
                // background highlights unless a large primary face or isolated background light
                // fixtures should yield to exposing the subject's face.
                if ev > 0 && f < targetFace {
                    if faceHighlightsTooHot(s) { return .infinity }
                    if faceExposureBlockedByBackground(s) {
                        return .infinity
                    }
                }
                return f - targetFace
            }
            params.exposure = (solvedEV * 20.0).rounded() / 20.0
        } else {
            // Subject/scene midtone anchor (~45% SDR), guarded against blowing out bright sunlit
            // or spotlighted subjects (even small ~0.5% stage speakers in wide press shots!).
            let anchorBefore = (useSubject ? (initial.subjectMidLuma ?? initial.p50) : initial.p50)
            let hasBrightHighlights = initial.p99 >= 0.84
                || initial.p995 >= 0.86
                || (initial.subjectPeakP95 ?? 0) >= 0.84
            let desiredMid: Float = {
                let raw: Float
                if isLowKeyScene { raw = min(anchorBefore + 0.08, 0.30) }
                else if initial.p50 > 0.68 { raw = 0.60 } // keep high-key / snowy scenes bright
                else if isUnderexposedWithLightFixtures { raw = 0.34 }
                else if hasBrightHighlights && anchorBefore < 0.38 {
                    raw = min(anchorBefore + 0.06, 0.38)
                } else {
                    raw = 0.45
                }
                return min(max(raw + exposureHintDelta, 0.24), 0.64)
            }()
            let maxEV: Double = {
                if isLowKeyScene { return 0.65 }
                if isUnderexposedWithLightFixtures { return 1.45 }
                if hasBrightHighlights { return 0.55 }
                return 1.25
            }()
            let maxSceneP99: Float = hasHDRHeadroom ? 0.985 : 0.945
            let maxSceneP995: Float = hasHDRHeadroom ? 0.992 : 0.960
            let maxSubjectP95: Float = 0.92

            let solvedEV = binarySearch(low: -1.4, high: maxEV, iterations: 11, fallback: 0) { ev in
                var trial = params
                trial.exposure = ev
                let s = measure(trial)
                let current = useSubject ? (s.subjectMidLuma ?? s.p50) : s.p50
                if ev > 0 {
                    if isUnderexposedWithLightFixtures {
                        // Guard the room/scene body (`p95`) and salient subject rather than letting
                        // 0.5–2.5% of already-clipped ceiling light fixtures freeze exposure at 0 EV.
                        if s.p95 > 0.86 { return .infinity }
                        if let subjPeak = s.subjectPeakP95, subjPeak > 0.90 { return .infinity }
                    } else {
                        if s.p98 > 0.955 || s.p99 > maxSceneP99 || s.p995 > maxSceneP995 { return .infinity }
                        if let subjPeak = s.subjectPeakP95, subjPeak > maxSubjectP95 { return .infinity }
                    }
                }
                return current - desiredMid
            }
            params.exposure = (solvedEV * 20.0).rounded() / 20.0

            // On flat no-face scenes whose brightest point still sits below 84% sRGB,
            // lift Exposure gently so Contrast and Highlights can reach >=90% cleanly.
            let checkExp = measure(params)
            if !isLowKeyScene && checkExp.p995 < 0.84 {
                let liftEV = binarySearch(low: params.exposure, high: min(params.exposure + 0.9, 1.35), iterations: 9, fallback: params.exposure) { ev in
                    var trial = params
                    trial.exposure = ev
                    return measure(trial).p995 - 0.90
                }
                params.exposure = (liftEV * 20.0).rounded() / 20.0
            }
        }

        // ── Step 2B: Contrast (gentle tonal spread — solved before Highlights/Shadows/Whites/Blacks) ──
        var afterExp = measure(params)
        if !isLowKeyScene {
            let dynamicSpan = afterExp.p95 - afterExp.p05
            let alreadyWideDynamicRange = dynamicSpan >= 0.68 && afterExp.p05 <= 0.18 && afterExp.p95 >= 0.82
            let contrastLiftBlockedByHighlights = afterExp.p98 > 0.955
                || afterExp.p99 > 0.975
                || (dynamicSpan > 0.78 && afterExp.p005 < 0.03)
            let needsContrastLift = !alreadyWideDynamicRange
                && !contrastLiftBlockedByHighlights
                && (afterExp.p005 > 0.032 || afterExp.p995 < 0.90 || (afterExp.p85 - afterExp.p15) < 0.46)
            let isTooHarsh = !isUnderexposedWithLightFixtures && afterExp.p01 < 0.005 && afterExp.p98 > 0.945 && afterExp.p95 > 0.80

            if isTooHarsh {
                let solvedContrast = binarySearch(low: -16, high: 0, iterations: 8, fallback: 0) { c in
                    var trial = params
                    trial.contrast = Int(c.rounded())
                    let s = measure(trial)
                    return s.p98 - 0.92
                }
                params.contrast = Int(solvedContrast.rounded())
                afterExp = measure(params)
            } else if needsContrastLift && !faceHighlightsTooHot(afterExp) {
                // Keep Contrast restrained (<= +14 for normal frames, up to +18 only when genuinely flat).
                let maxContrast: Double = dynamicSpan < 0.45 ? 18 : 14
                let solvedContrast = binarySearch(low: 0, high: maxContrast, iterations: 8, fallback: 0) { c in
                    var trial = params
                    trial.contrast = Int(c.rounded())
                    let s = measure(trial)
                    if faceHighlightsTooHot(s) { return .infinity }
                    if s.p98 > 0.955 || s.p99 > 0.975 { return .infinity }
                    if s.p01 < 0.005 && afterExp.p01 >= 0.012 { return .infinity }
                    if (s.p95 - s.p05) > 0.78 && s.p005 < 0.03 { return .infinity }
                    let blackRemaining = max(0, s.p005 - 0.025)
                    let whiteShortfall = max(0, (faceContainsBrightest ? 0.91 : 0.925) - s.p995)
                    let spreadShortfall = max(0, 0.48 - (s.p85 - s.p15)) * 0.5
                    let deficit = max(blackRemaining, max(whiteShortfall, spreadShortfall))
                    return deficit > 0.005 ? -deficit : 0.01
                }
                params.contrast = Int(solvedContrast.rounded())
                afterExp = measure(params)
            }
        }

        // ── Step 2C: Highlights & Shadows (strictly bounded within ±40) ──
        let whitePointTarget: Float = {
            if isLowKeyScene { return min(afterExp.p995 + 0.10, 0.72) }
            if faceContainsBrightest { return 0.92 }
            return 0.94
        }()
        let whitePointMinCheck: Float = faceContainsBrightest ? 0.90 : 0.92

        // Highlights: recover hot forehead/cheek hotspots or crowded skies, or gently lift a flat top end.
        if faceHighlightsTooHot(afterExp) {
            let solvedSkinHL = binarySearch(low: -maxHighlightAdj, high: 0, iterations: 9, fallback: 0) { hl in
                var trial = params
                trial.highlights = Int(hl.rounded())
                let s = measure(trial)
                let err99 = (s.facePeakP99 ?? 0) - (maxFacePeakP99 - 0.01)
                let err95 = (s.facePeakP95 ?? 0) - (maxFacePeakP95 - 0.01)
                return max(err99, err95)
            }
            params.highlights = Int(solvedSkinHL.rounded())
            afterExp = measure(params)
        } else if afterExp.p98 > 0.935 || afterExp.p995 > 0.985 {
            let solvedHL = binarySearch(low: -maxHighlightAdj, high: 0, iterations: 9, fallback: 0) { hl in
                var trial = params
                trial.highlights = Int(hl.rounded())
                let s = measure(trial)
                if s.p995 < 0.92 { return -.infinity }
                return s.p98 - 0.90
            }
            params.highlights = Int(solvedHL.rounded())
            afterExp = measure(params)
        } else if !isLowKeyScene && !faceContainsBrightest && afterExp.p995 < whitePointMinCheck {
            let solvedHL = binarySearch(low: 0, high: maxHighlightAdj, iterations: 9, fallback: 0) { hl in
                var trial = params
                trial.highlights = Int(hl.rounded())
                let s = measure(trial)
                if faceHighlightsTooHot(s) { return .infinity }
                return s.p995 - whitePointTarget
            }
            params.highlights = Int(solvedHL.rounded())
            afterExp = measure(params)
        }

        // Shadows: lift backlit faces or dark shadows, or gently deepen milky floors (within ±40).
        var afterHL = measure(params)
        if let targetFace = targetFaceLuma, let faceNow = afterHL.faceLitLuma,
           faceNow < targetFace - 0.03 {
            // Keep dark/hazy black floors crisp: evaluate with the Blacks trim budget (-maxBlackAdj)
            // in mind so Shadows cannot wash out arena/indoor darks into milky gray while chasing a
            // midtone face. True backlit portraits with clean deep darks still get full lift.
            let severeFaceDeficit = faceNow < targetFace - 0.14
            let shadowCap: Double = (faceNow >= 0.45 && !severeFaceDeficit) ? 20 : maxShadowAdj
            let maxBlackFloorWithTrim: Float = max(0.035, min(initial.p005, 0.048))
            var baselineTrimTrial = params
            baselineTrimTrial.blacks = -Int(maxBlackAdj)
            let baselineTrimmedP005 = measure(baselineTrimTrial).p005
            let solvedShadows = binarySearch(low: 0, high: shadowCap, iterations: 9, fallback: 0) { sh in
                var trial = params
                trial.shadows = Int(sh.rounded())
                if sh > 0 {
                    var trimTrial = trial
                    trimTrial.blacks = -Int(maxBlackAdj)
                    let trimmed = measure(trimTrial)
                    let floorLimit: Float = severeFaceDeficit
                        ? max(maxBlackFloorWithTrim, baselineTrimmedP005 + 0.075)
                        : maxBlackFloorWithTrim
                    if trimmed.p005 > floorLimit && trimmed.p005 > initial.p005 - 0.005 {
                        return .infinity
                    }
                }
                return (measure(trial).faceLitLuma ?? faceNow) - targetFace
            }
            params.shadows = Int(solvedShadows.rounded())
            afterHL = measure(params)
        } else if isBacklitForegroundSubject, let subjNow = afterHL.subjectMidLuma, subjNow < 0.42 {
            let solvedShadows = binarySearch(low: 0, high: maxShadowAdj, iterations: 9) { sh in
                var trial = params
                trial.shadows = Int(sh.rounded())
                return (measure(trial).subjectMidLuma ?? subjNow) - 0.44
            }
            params.shadows = Int(solvedShadows.rounded())
            afterHL = measure(params)
        } else if !useFace && afterHL.p15 < 0.08 && (afterHL.p90 > 0.78 || isUnderexposedWithLightFixtures) {
            let maxLift: Double = isUnderexposedWithLightFixtures ? 30 : 35
            let solvedShadows = binarySearch(low: 0, high: maxLift, iterations: 8) { sh in
                var trial = params
                trial.shadows = Int(sh.rounded())
                return measure(trial).p15 - 0.105
            }
            params.shadows = Int(solvedShadows.rounded())
            afterHL = measure(params)
        } else if afterHL.p005 > 0.075 {
            // Only deepen shadows when the black floor is still visibly milky/hazy (> 7.5% sRGB)
            // after Exposure & Contrast; healthy landscapes with dark trees stay untouched.
            let faceIsLow = targetFaceLuma.map { (afterHL.faceLitLuma ?? $0) < $0 - 0.03 } ?? false
            if !faceIsLow {
                let shadowFloor: Double = afterHL.p005 > 0.12 ? -maxShadowAdj : -24
                let solvedShadowsDown = binarySearch(low: shadowFloor, high: 0, iterations: 8) { sh in
                    var trial = params
                    trial.shadows = Int(sh.rounded())
                    return measure(trial).p005 - 0.030
                }
                params.shadows = Int(solvedShadowsDown.rounded())
                afterHL = measure(params)
            }
        }

        // ── Step 2C.5: Post-Highlights/Shadows Contrast Recovery ──
        // If Step 2B skipped Contrast only because Highlights had not yet pulled the top end down
        // (or if lifting Shadows to expose a face left the black floor and midtones visibly flat),
        // apply restrained positive Contrast now that highlight headroom is known.
        if !isLowKeyScene && params.contrast == 0 && (params.highlights < 0 || params.shadows >= 15) && !faceHighlightsTooHot(afterHL) {
            let postSpan = afterHL.p95 - afterHL.p05
            let postBlockedByHighlights = afterHL.p98 > 0.955
                || afterHL.p99 > 0.975
                || (postSpan > 0.78 && afterHL.p005 < 0.03)
            let postAlreadyWide = postSpan >= 0.68 && afterHL.p05 <= 0.14 && afterHL.p95 >= 0.82 && afterHL.p005 <= 0.035
            let postNeedsContrast = !postAlreadyWide
                && !postBlockedByHighlights
                && (afterHL.p005 > 0.032 || (afterHL.p85 - afterHL.p15) < 0.46 || (params.shadows >= 15 && afterHL.p005 > 0.025))
            if postNeedsContrast {
                let maxContrast: Double = postSpan < 0.45 ? 18 : 14
                let solvedContrast = binarySearch(low: 0, high: maxContrast, iterations: 8, fallback: 0) { c in
                    var trial = params
                    trial.contrast = Int(c.rounded())
                    let s = measure(trial)
                    if faceHighlightsTooHot(s) { return .infinity }
                    if s.p98 > 0.955 || s.p99 > 0.975 { return .infinity }
                    if s.p01 < 0.005 && afterHL.p01 >= 0.012 { return .infinity }
                    if (s.p95 - s.p05) > 0.78 && s.p005 < 0.03 { return .infinity }
                    if let targetFace = targetFaceLuma,
                       let faceBase = afterHL.faceLitLuma,
                       let faceNow = s.faceLitLuma,
                       faceBase < targetFace - 0.04,
                       faceNow < faceBase - 0.005 {
                        return .infinity
                    }
                    let blackRemaining = max(0, s.p005 - 0.025)
                    let whiteShortfall = max(0, (faceContainsBrightest ? 0.91 : 0.925) - s.p995)
                    let spreadShortfall = max(0, 0.48 - (s.p85 - s.p15)) * 0.5
                    let deficit = max(blackRemaining, max(whiteShortfall, spreadShortfall))
                    return deficit > 0.005 ? -deficit : 0.01
                }
                let roundedC = Int(solvedContrast.rounded())
                if roundedC > 0 {
                    params.contrast = roundedC
                    afterHL = measure(params)
                }
            }
        }

        // ── Step 2D: Fine Endpoint Trim — Whites (±10) & Blacks (±15) ──
        var afterSh = afterHL

        // Whites (±10): trim hot forehead highlights down or gently kiss >=90% white ceiling.
        if faceHighlightsTooHot(afterSh) {
            let trimW = binarySearch(low: -maxWhiteAdj, high: 0, iterations: 8) { w in
                var trial = params
                trial.whites = Int(w.rounded())
                let s = measure(trial)
                let err99 = (s.facePeakP99 ?? 0) - (maxFacePeakP99 - 0.008)
                let err95 = (s.facePeakP95 ?? 0) - (maxFacePeakP95 - 0.008)
                return max(err99, err95)
            }
            params.whites = Int(trimW.rounded())
            afterSh = measure(params)
        } else if !isLowKeyScene && afterSh.p995 < whitePointMinCheck {
            let liftW = binarySearch(low: 0, high: maxWhiteAdj, iterations: 8, fallback: 0) { w in
                var trial = params
                trial.whites = Int(w.rounded())
                let s = measure(trial)
                if faceHighlightsTooHot(s) { return .infinity }
                return s.p995 - whitePointTarget
            }
            params.whites = Int(liftW.rounded())
            afterSh = measure(params)
        } else if afterSh.p995 > 0.992 && afterSh.p98 > 0.96 {
            let pullW = binarySearch(low: -maxWhiteAdj, high: 0, iterations: 8) { w in
                var trial = params
                trial.whites = Int(w.rounded())
                return measure(trial).p995 - 0.965
            }
            params.whites = Int(pullW.rounded())
            afterSh = measure(params)
        }

        // Blacks (±15): anchor lifted/milky shadow floors toward ~1.5% without crushing healthy darks.
        if afterSh.p005 > 0.025 {
            let pullB = binarySearch(low: -maxBlackAdj, high: 0, iterations: 8) { b in
                var trial = params
                trial.blacks = Int(b.rounded())
                return measure(trial).p005 - 0.015
            }
            params.blacks = Int(pullB.rounded())
            afterSh = measure(params)
        } else if afterSh.p01 < 0.004 && afterSh.p15 < 0.12 {
            let liftB = binarySearch(low: 0, high: maxBlackAdj, iterations: 8) { b in
                var trial = params
                trial.blacks = Int(b.rounded())
                return measure(trial).p01 - 0.012
            }
            params.blacks = Int(liftB.rounded())
            afterSh = measure(params)
        }

        // ── Step 2E: Final Face Exposure Micro-Nudge ──
        if let targetFace = targetFaceLuma, let faceNow = afterSh.faceLitLuma,
           abs(faceNow - targetFace) > 0.025 {
            let baseEV = params.exposure
            let fineMaxEV = (faceIsPrimarySubject || faceHasIsolatedBackgroundLights)
                ? min(maxFaceEV + 0.25, baseEV + 0.40)
                : min(1.8, baseEV + 0.40)
            let fineEV = binarySearch(
                low: max(-1.5, baseEV - 0.40),
                high: fineMaxEV,
                iterations: 8,
                fallback: baseEV
            ) { ev in
                var trial = params
                trial.exposure = ev
                let s = measure(trial)
                if ev > baseEV && (faceExposureBlockedByBackground(s) || faceHighlightsTooHot(s)) {
                    return .infinity
                }
                return (s.faceLitLuma ?? targetFace) - targetFace
            }
            params.exposure = (fineEV * 20.0).rounded() / 20.0
            afterSh = measure(params)
        }

        // Final forehead highlight guard (within the ±10 whites / ±40 highlights budgets).
        if faceHighlightsTooHot(afterSh) {
            if params.whites > -Int(maxWhiteAdj) {
                let trimW = binarySearch(low: -maxWhiteAdj, high: Double(params.whites), iterations: 8) { w in
                    var trial = params
                    trial.whites = Int(w.rounded())
                    let s = measure(trial)
                    let err99 = (s.facePeakP99 ?? 0) - (maxFacePeakP99 - 0.008)
                    let err95 = (s.facePeakP95 ?? 0) - (maxFacePeakP95 - 0.008)
                    return max(err99, err95)
                }
                params.whites = Int(trimW.rounded())
                afterSh = measure(params)
            }
            if faceHighlightsTooHot(afterSh) && params.highlights > -Int(maxHighlightAdj) {
                let trimHL = binarySearch(low: -maxHighlightAdj, high: Double(params.highlights), iterations: 8) { hl in
                    var trial = params
                    trial.highlights = Int(hl.rounded())
                    let s = measure(trial)
                    let err99 = (s.facePeakP99 ?? 0) - (maxFacePeakP99 - 0.008)
                    let err95 = (s.facePeakP95 ?? 0) - (maxFacePeakP95 - 0.008)
                    return max(err99, err95)
                }
                params.highlights = Int(trimHL.rounded())
                afterSh = measure(params)
            }
            if faceHighlightsTooHot(afterSh) {
                // If Whites and Highlights have reached their budgets while forehead speculars
                // still exceed the safe skin ceiling (e.g. under the deferred post-layer shoulder),
                // pull Exposure back gently until skin highlights sit below the cap.
                let trimEV = binarySearch(
                    low: max(-1.5, params.exposure - 0.50),
                    high: params.exposure,
                    iterations: 8,
                    fallback: params.exposure
                ) { ev in
                    var trial = params
                    trial.exposure = ev
                    let s = measure(trial)
                    let err99 = (s.facePeakP99 ?? 0) - (maxFacePeakP99 - 0.008)
                    let err95 = (s.facePeakP95 ?? 0) - (maxFacePeakP95 - 0.008)
                    return max(err99, err95)
                }
                params.exposure = (trimEV * 20.0).rounded() / 20.0
            }
        }

        return ToneOutcome(
            params: params,
            usedFaceExposure: useFace,
            usedForegroundMask: useForeground,
            usedSaliencyFallback: useSaliency,
            targetFaceLuma: targetFaceLuma,
            faceContainsBrightestHighlight: faceContainsBrightest,
            melaninWeight: melaninWeight,
            faceToSceneRatio: computedFaceToSceneRatio,
            initialP95: initial.p95,
            clippedFraction: clippedFraction,
            isUnderexposedWithLightFixtures: isUnderexposedWithLightFixtures || faceHasIsolatedBackgroundLights
        )
    }

    // MARK: - Stage 3: Saturation Solver (Vibrance Left Untouched)

    private struct ChromaMetrics {
        let median: Float
        let p90: Float
    }

    private struct ColorOutcome {
        let saturation: Int
        let medianChromaAfter: Float
    }

    private func solveAutoColor(
        postToneScene: [SIMD3<Float>],
        postToneFace: [SIMD3<Float>],
        existingVibrance: Float = 0,
        hasHDRHeadroom: Bool,
        isHDREditMode: Bool = false
    ) -> ColorOutcome {
        func evaluate(saturation: Int) -> (scene: ChromaMetrics, faceP70: Float?) {
            let s = 1.0 + Float(saturation) / 100.0
            let coloredScene = Self.applyColor(to: postToneScene, vibrance: existingVibrance, saturation: s)
            let displayScene = Self.applyOutputTonemapIfNeeded(
                coloredScene,
                hasHDRHeadroom: hasHDRHeadroom,
                isHDREditMode: isHDREditMode
            )
            let sceneM = Self.sceneChromaMetrics(displayScene)

            let faceP75: Float?
            if postToneFace.count >= 6 {
                let coloredFace = Self.applyColor(to: postToneFace, vibrance: existingVibrance, saturation: s)
                let displayFace = Self.applyOutputTonemapIfNeeded(
                    coloredFace,
                    hasHDRHeadroom: hasHDRHeadroom,
                    isHDREditMode: isHDREditMode
                )
                // Measure clean mid-lit skin pixels only (exclude shadow noise and desaturated
                // forehead speculars so bright glare cannot mask oversaturated cheeks).
                let midSkinRadii = displayFace.compactMap { p -> Float? in
                    let y = Self.sdrLuma(p)
                    guard y >= 0.18 && y <= 0.85 else { return nil }
                    return Self.vectorscopeChromaRadius(p)
                }
                let radii = midSkinRadii.count >= 4 ? midSkinRadii : displayFace.map(Self.vectorscopeChromaRadius)
                faceP75 = Self.percentile(radii, 0.75)
            } else {
                faceP75 = nil
            }
            return (sceneM, faceP75)
        }

        let initialEval = evaluate(saturation: 0)
        let initialMetrics = initialEval.scene
        let initialFaceChroma = initialEval.faceP70

        // Monochrome / near-B&W guard: check both scene and face chroma so portraits against
        // neutral gray/white/black studio backdrops still get proper skin saturation protection.
        guard max(initialMetrics.p90, initialFaceChroma ?? 0) >= 0.018 else {
            return ColorOutcome(saturation: 0, medianChromaAfter: initialMetrics.median)
        }
        // BT.709 vectorscope radius targets (evaluated strictly AFTER White Balance + Tone/Contrast):
        // Healthy real-world skin p75 sits around ~0.105–0.150, leaving a wide calm deadband where
        // Saturation stays at 0. Keep Saturation strictly bounded within ±10 so Auto Draft never
        // washes out or overcooks a photo's natural color.
        let maxSaturationAdj: Double = 10
        let targetMedian: Float = 0.105
        let maxSceneP90: Float = 0.255
        let maxFaceBoostChroma: Float = 0.130
        let facePullbackThreshold: Float = 0.168
        let facePullbackTarget: Float = 0.150

        // Case 1: Genuinely oversaturated scene or hot skin → pull saturation down gently (within -10...0).
        if initialMetrics.p90 > 0.34 || (initialFaceChroma ?? 0) > facePullbackThreshold {
            let solvedSat = binarySearch(low: -maxSaturationAdj, high: 0, iterations: 8, fallback: 0) { sat in
                let res = evaluate(saturation: Int(sat.rounded()))
                let sceneErr = res.scene.p90 - 0.315
                let faceErr = (res.faceP70 ?? 0) - facePullbackTarget
                return max(sceneErr, faceErr)
            }
            let sat = Int(solvedSat.rounded())
            let final = evaluate(saturation: sat)
            return ColorOutcome(saturation: sat, medianChromaAfter: final.scene.median)
        }

        // Case 2: Genuinely flat / muted image → gentle uniform Saturation lift (within 0...+10)
        // only when post-WB, post-contrast skin still has headroom.
        var saturation = 0
        let faceHasRoom = (initialFaceChroma ?? 0) < maxFaceBoostChroma - 0.005
        if initialMetrics.median < targetMedian - 0.012
            && initialMetrics.p90 < maxSceneP90 - 0.015
            && faceHasRoom {
            let solvedSat = binarySearch(low: 0, high: maxSaturationAdj, iterations: 8, fallback: 0) { sat in
                let res = evaluate(saturation: Int(sat.rounded()))
                if res.scene.p90 > maxSceneP90 { return .infinity }
                if let f = res.faceP70, f > maxFaceBoostChroma { return .infinity }
                return res.scene.median - targetMedian
            }
            saturation = Int(solvedSat.rounded())
        }

        let final = evaluate(saturation: saturation)
        return ColorOutcome(saturation: saturation, medianChromaAfter: final.scene.median)
    }

    // MARK: - Exact Shader-Matched Pipeline Helpers

    /// Extracts the exact 3×3 linearized white-balance matrix matching `MetalEditPipeline.extractWBMatrix`.
    static func extractWBMatrix(
        temperature: Double,
        tint: Double,
        reference: (temperature: Double, tint: Double)
    ) -> simd_float3x3 {
        BradfordWhiteBalance.matrix(
            temperature: temperature,
            tint: tint,
            reference: reference
        )
    }

    static func linearToSRGB(_ x: Float) -> Float {
        guard x.isFinite else { return 0 }
        let c = min(max(x, 0), 1)
        return c <= 0.0031308 ? 12.92 * c : 1.055 * powf(c, 1.0 / 2.4) - 0.055
    }

    static func srgbToLinear(_ x: Float) -> Float {
        guard x.isFinite else { return 0 }
        let c = min(max(x, 0), 1)
        return c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4)
    }

    static func sdrLuma(_ rgb: SIMD3<Float>) -> Float {
        0.2126 * linearToSRGB(rgb.x) + 0.7152 * linearToSRGB(rgb.y) + 0.0722 * linearToSRGB(rgb.z)
    }

    /// BT.709 (Cb, Cr) vectorscope coordinates — exact match to `ScopeShaders.metal:1270-1271`.
    static func vectorscopeCbCr(_ linearRGB: SIMD3<Float>) -> SIMD2<Float> {
        let r = linearToSRGB(linearRGB.x)
        let g = linearToSRGB(linearRGB.y)
        let b = linearToSRGB(linearRGB.z)
        let cb = -0.1146 * r - 0.3854 * g + 0.5000 * b
        let cr =  0.5000 * r - 0.4542 * g - 0.0458 * b
        return SIMD2<Float>(cb, cr)
    }

    static func vectorscopeChromaRadius(_ linearRGB: SIMD3<Float>) -> Float {
        let cbcr = vectorscopeCbCr(linearRGB)
        return hypotf(cbcr.x, cbcr.y)
    }

    /// Exposure-invariant vectorscope skin-tone angle offset (in radians) relative to
    /// `vectorscopeSkinAngle` (`2.146 rad ≈ 123°`). Positive values mean shifted toward
    /// yellow-green; negative values mean shifted toward red-magenta.
    static func vectorscopeSkinAngleOffset(
        for linearRGB: SIMD3<Float>
    ) -> (angleOffset: Float, chromaRadius: Float, projection: Float)? {
        let maxC = max(linearRGB.x, max(linearRGB.y, linearRGB.z))
        guard maxC.isFinite && maxC > 1e-5 else { return nil }
        let normalized = linearRGB * (0.42 / maxC)
        let cbcr = vectorscopeCbCr(normalized)
        let radius = hypotf(cbcr.x, cbcr.y)
        guard radius.isFinite && radius > 1e-5 else { return nil }
        let angle = atan2f(cbcr.y, cbcr.x)
        let delta = atan2f(sinf(angle - vectorscopeSkinAngle), cosf(angle - vectorscopeSkinAngle))
        let proj = cbcr.x * skinDirCos + cbcr.y * skinDirSin
        return (delta, radius, proj)
    }

    private static func sceneChromaMetrics(_ displayLinearPixels: [SIMD3<Float>]) -> ChromaMetrics {
        var radii: [Float] = []
        radii.reserveCapacity(displayLinearPixels.count)
        for p in displayLinearPixels {
            let y = sdrLuma(p)
            // Exclude deep shadow noise and clipped highlights (matches how colorists read a vectorscope).
            guard y >= 0.08 && y <= 0.94 else { continue }
            radii.append(vectorscopeChromaRadius(p))
        }
        guard !radii.isEmpty else { return ChromaMetrics(median: 0, p90: 0) }
        radii.sort()
        return ChromaMetrics(
            median: percentileSorted(radii, 0.50),
            p90: percentileSorted(radii, 0.90)
        )
    }

    private static func applyMatrix(_ matrix: simd_float3x3, to pixels: [SIMD3<Float>]) -> [SIMD3<Float>] {
        if matrix == matrix_identity_float3x3 { return pixels }
        return pixels.map { matrix * $0 }
    }

    private static func sampleLUT(_ lut: [Float], at x: Float) -> Float {
        guard lut.count >= 2 else { return x.isFinite ? x : 0 }
        let safeX = x.isFinite ? x : 0
        let domainMin = ToneCurveGenerator.domainMin
        let range = ToneCurveGenerator.domainMax - domainMin
        let u = min(max((safeX - domainMin) / range, 0), 1)
        let fIdx = u * Float(lut.count - 1)
        let i0 = min(max(Int(fIdx), 0), lut.count - 2)
        let frac = fIdx - Float(i0)
        return lut[i0] * (1.0 - frac) + lut[i0 + 1] * frac
    }

    private static func applyToneLUTPixel(
        _ rgb: SIMD3<Float>,
        lut: [Float],
        isHDREditMode: Bool,
        positiveEV: Float = 0
    ) -> SIMD3<Float> {
        var out = SIMD3<Float>(
            sampleLUT(lut, at: rgb.x),
            sampleLUT(lut, at: rgb.y),
            sampleLUT(lut, at: rgb.z)
        )
        if positiveEV > 0.001 {
            out = SIMD3<Float>(
                ToneCurveGenerator.applyExposureHighlightShoulder(out.x, positiveEV: positiveEV, isHDR: isHDREditMode),
                ToneCurveGenerator.applyExposureHighlightShoulder(out.y, positiveEV: positiveEV, isHDR: isHDREditMode),
                ToneCurveGenerator.applyExposureHighlightShoulder(out.z, positiveEV: positiveEV, isHDR: isHDREditMode)
            )
        }
        // Exact SDR highlight desaturation from EditAdjustmentsShared.h (skipped in HDR Edit Mode).
        if !isHDREditMode {
            let lum = 0.2126 * out.x + 0.7152 * out.y + 0.0722 * out.z
            let t = min(max((lum - 0.85) / (1.6 - 0.85), 0), 1)
            let desat = t * t * (3.0 - 2.0 * t) * 0.40
            out = out + (SIMD3<Float>(repeating: lum) - out) * desat
        }
        return out
    }

    private static func applyTone(
        to pixels: [SIMD3<Float>],
        params: ToneParameters,
        hasHDRHeadroom: Bool,
        isHDREditMode: Bool = false
    ) -> [SIMD3<Float>] {
        let settings = params.toCameraRawSettings(hasHDRHeadroom: hasHDRHeadroom, isHDREditMode: isHDREditMode)
        if ToneCurveGenerator.isIdentity(settings: settings) { return pixels }
        let lut = ToneCurveGenerator.generateLUT(settings: settings, includeOutputToneMap: false)
        let positiveEV = max(Float(settings.exposure2012 ?? 0), 0)
        return pixels.map {
            applyToneLUTPixel($0, lut: lut, isHDREditMode: isHDREditMode, positiveEV: positiveEV)
        }
    }

    private static func evalSDRLumas(
        _ pixels: [SIMD3<Float>],
        lut: [Float],
        isIdentityLUT: Bool,
        hasHDRHeadroom: Bool,
        isHDREditMode: Bool,
        positiveEV: Float = 0
    ) -> [Float] {
        let applyOutputTonemap = hasHDRHeadroom && !isHDREditMode
        return pixels.map { p in
            var c = isIdentityLUT
                ? p
                : applyToneLUTPixel(p, lut: lut, isHDREditMode: isHDREditMode, positiveEV: positiveEV)
            if applyOutputTonemap {
                c = SIMD3<Float>(
                    ToneCurveGenerator.sdrOutputToneMap(c.x),
                    ToneCurveGenerator.sdrOutputToneMap(c.y),
                    ToneCurveGenerator.sdrOutputToneMap(c.z)
                )
            }
            return sdrLuma(c)
        }
    }

    /// Exact vibrance + saturation math from `EditAdjustments.metal:411-425`.
    private static func applyColor(
        to pixels: [SIMD3<Float>],
        vibrance: Float,
        saturation: Float
    ) -> [SIMD3<Float>] {
        pixels.map { p in
            var c = p
            if abs(vibrance) > 0.001 {
                let lum = 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
                let maxC = max(c.x, max(c.y, c.z))
                let minC = min(c.x, min(c.y, c.z))
                let sat: Float = maxC > 0.001 ? ((maxC - minC) / maxC) : 0
                let boost = vibrance * (1.0 - sat)
                c = SIMD3<Float>(repeating: lum) + (c - SIMD3<Float>(repeating: lum)) * (1.0 + boost)
            }
            if abs(saturation - 1.0) > 0.001 {
                let lum = 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
                c = SIMD3<Float>(repeating: lum) + (c - SIMD3<Float>(repeating: lum)) * saturation
            }
            return c
        }
    }

    private static func applyOutputTonemapIfNeeded(
        _ pixels: [SIMD3<Float>],
        hasHDRHeadroom: Bool,
        isHDREditMode: Bool = false
    ) -> [SIMD3<Float>] {
        guard hasHDRHeadroom && !isHDREditMode else { return pixels }
        return pixels.map {
            SIMD3<Float>(
                ToneCurveGenerator.sdrOutputToneMap($0.x),
                ToneCurveGenerator.sdrOutputToneMap($0.y),
                ToneCurveGenerator.sdrOutputToneMap($0.z)
            )
        }
    }

    // MARK: - Math Utilities

    /// Monotone root finder (`error(x) < 0` means increase `x`, `error(x) > 0` means decrease `x`).
    /// Guard rejections return `+.infinity` (too high) or `-.infinity` (too low) so they steer the
    /// search away from infeasible values without ever being selected as `bestX`.
    private func binarySearch(
        low: Double,
        high: Double,
        iterations: Int,
        fallback: Double? = nil,
        error: (Double) -> Float
    ) -> Double {
        var lo = low
        var hi = high
        let defaultFallback = fallback ?? ((low <= 0 && high >= 0) ? 0 : low)
        var bestX = defaultFallback
        var bestAbs = Float.greatestFiniteMagnitude
        var foundFeasible = false
        for _ in 0..<iterations {
            let mid = (lo + hi) * 0.5
            let err = error(mid)
            if err.isFinite {
                let absErr = abs(err)
                if absErr < bestAbs {
                    bestAbs = absErr
                    bestX = mid
                    foundFeasible = true
                }
            }
            if err < 0 {
                lo = mid
            } else {
                hi = mid
            }
        }
        return foundFeasible ? bestX : defaultFallback
    }

    private static func evenlySubsampled<T>(_ items: [T], maxCount: Int) -> [T] {
        guard items.count > maxCount, maxCount > 0 else { return items }
        let strideStep = Double(items.count) / Double(maxCount)
        var out: [T] = []
        out.reserveCapacity(maxCount)
        var cursor = 0.0
        while out.count < maxCount && Int(cursor) < items.count {
            out.append(items[Int(cursor)])
            cursor += strideStep
        }
        return out
    }

    static func percentile(_ values: [Float], _ q: Float) -> Float {
        guard !values.isEmpty else { return 0 }
        return percentileSorted(values.sorted(), q)
    }

    private static func percentileSorted(_ sorted: [Float], _ q: Float) -> Float {
        guard !sorted.isEmpty else { return 0 }
        let clamped = min(max(q, 0), 1)
        let pos = clamped * Float(sorted.count - 1)
        let lo = Int(pos)
        let hi = min(lo + 1, sorted.count - 1)
        let frac = pos - Float(lo)
        return sorted[lo] * (1.0 - frac) + sorted[hi] * frac
    }
}
