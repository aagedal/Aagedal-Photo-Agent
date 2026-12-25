import AppKit
import CoreImage
import Darwin
import ImageIO
import UniformTypeIdentifiers
import os

nonisolated private let editedRendererLog = Logger(
    subsystem: "com.aagedal.photo-agent",
    category: "EditedImageRenderer"
)

nonisolated struct AdvancedExportRenderedArtifact: @unchecked Sendable {
    let referenceImage: CGImage
    let outputURL: URL
    let pixelWidth: Int
    let pixelHeight: Int
}

nonisolated enum EditedImageRenderer {

    /// Controls what a format export does when its derived filename is already present.
    /// Interactive local exports append a number so they can never overwrite a source,
    /// an existing rendition, or another selected source with the same basename.
    enum OutputCollisionPolicy: Sendable {
        case replaceExisting
        case appendNumber
    }

    /// Fixed color target for rendered RAW archives. Keeping it independent of general
    /// export preferences makes JPEG XL and TIFF archives consistent HDR masters.
    static let rawArchiveConversionGamut: TargetColorGamut = .rec2020
    static let rawArchiveConversionColorSpace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)!

    /// A decoded export source whose pixels are already in the frame `applyWithCrop`
    /// maps sensor-frame crop/mask/watermark geometry into.
    private struct ExportSource {
        let image: CIImage
        let settings: CameraRawSettings?
        let pixelOrientation: Int
    }

    /// How `prepareExportSource` chooses the frame the decoded pixels end up in.
    enum ExportOrientationPolicy {
        /// Develop renders: rotate into the sidecar-first display orientation.
        case display
        /// Unedited RAW archives, which ship with a copy of the source's XMP sidecar.
        /// That sidecar's Camera Raw crop/masks and (via `RAWArchiveService`) its
        /// orientation are expressed in the sensor frame, so when a sidecar exists the
        /// pixels go back to the sensor frame (orientation 1) and the copied sidecar
        /// orients them, exactly as it does the original RAW. Without a sidecar nothing
        /// else carries the orientation, so the file orientation stays baked in.
        case rawArchive
    }

    private static var rawExtensions: Set<String> { SupportedImageFormats.rawExtensions }

    /// Decodes `sourceURL` for an export render.
    ///
    /// Orientation: every decode below (CIRAWFilter, `.applyOrientationProperty`) bakes
    /// the FILE's embedded tag into the pixels, but RAW and C2PA/sidecar-only rotations
    /// live in the sidecar, which wins (single source of truth). With the `.display`
    /// policy the pixels are rotated file → display before any editing, and that display
    /// orientation is reported as the pixels' frame. This is exactly how Develop renders
    /// (`DevelopSourceDecodeService.orientedToTarget` + upload with
    /// `exifOrientation: targetOrientation`), so crops, masks and watermarks land where the
    /// user placed them, and watermarks stay upright. See `ExportOrientationPolicy` for
    /// RAW archives.
    ///
    /// Adaptive (gain-map) JPEG/HEIC sources: Develop and the edited previews always
    /// decode them expanded, so any develop edit was tuned against the expanded rendition
    /// (e.g. -1 EV pulling gain-map highlights back into range) and the export keeps that
    /// decode. Only an SDR output of a photo with no pixel-affecting edits (geometry
    /// aside) decodes the container's own SDR base rendition, which is what the grid
    /// thumbnail and every SDR viewer show for it; expanding that and encoding 8-bit
    /// hard-clipped the gain-map highlights.
    ///
    /// `maximumOutputPixelSize`: when a resolution limit is set and every enabled effect
    /// scales with image size, the source is decoded near the needed size instead of at
    /// full resolution (see `exportDecodeMaxPixelSize`). The caller's final
    /// `limitedForExport` still performs the exact sizing.
    private static func prepareExportSource(
        from sourceURL: URL,
        cameraRaw: CameraRawSettings?,
        rawDecodeProfile: RAWDecodeProfile? = nil,
        outputIsHDR: Bool,
        orientationPolicy: ExportOrientationPolicy = .display,
        maximumOutputPixelSize: Int? = nil
    ) throws -> ExportSource {
        var input: CIImage
        var effectiveSettings = cameraRaw

        let fileOrientation = FullScreenImageCache.fileEXIFOrientation(at: sourceURL)
        let requestedOrientation: Int
        switch orientationPolicy {
        case .display:
            requestedOrientation = FullScreenImageCache.displayOrientation(
                for: sourceURL, fallback: fileOrientation)
        case .rawArchive:
            requestedOrientation = XMPSidecarService().sidecarExists(for: sourceURL)
                ? 1
                : fileOrientation
        }
        // Shared with every browse/preview render so they all edit in the same frame.
        // `orientationCorrection` models only the four rotations; never claim a mirrored
        // frame the pixels were not actually moved into.
        let targetOrientation = FullScreenImageCache.editFrameOrientation(
            fileOrientation: fileOrientation,
            displayOrientation: requestedOrientation
        )

        let decodeMaxPixelSize = exportDecodeMaxPixelSize(
            maximumOutputPixelSize: maximumOutputPixelSize,
            settings: cameraRaw,
            orientation: targetOrientation,
            sourcePixelSize: maximumOutputPixelSize == nil
                ? nil
                : FullScreenImageCache.nativePixelSize(of: sourceURL)
        )

        if rawExtensions.contains(sourceURL.pathExtension.lowercased()) {
            // Full-quality CIRAWFilter decode for export (no draft mode). Always decodes
            // with full EDR headroom; SDR output is rolled off by the tone pipeline.
            //
            // A reduced decode (resolution limit) lets CIRAWFilter apply its default
            // sharpening and noise reduction at that scale, so micro-contrast and noise
            // differ slightly from a full decode + downscale. This is deliberate: Develop's
            // fit-to-view source goes through the same `loadRAWImage(maxPixelSize:)` →
            // `RAWSourceDecoder.decode` path, with the same (default) CIRAWFilter detail and
            // NR settings, decode profile and decoder version, so the reduced export
            // matches what the user saw while editing.
            let effectiveDecodeProfile = rawDecodeProfile ?? cameraRaw?.rawDecodeProfile
            var rawResult = FullScreenImageCache.loadRAWImage(
                from: sourceURL,
                draftMode: false,
                maxPixelSize: decodeMaxPixelSize,
                decodeProfile: effectiveDecodeProfile
            )
            // The scale factor is derived from header dimensions. Should the decoder hand
            // back fewer pixels than requested, never let that shrink the export.
            if let decodeMaxPixelSize, let decoded = rawResult,
               max(decoded.image.extent.width, decoded.image.extent.height) < decodeMaxPixelSize * 0.98 {
                rawResult = FullScreenImageCache.loadRAWImage(
                    from: sourceURL,
                    draftMode: false,
                    decodeProfile: effectiveDecodeProfile
                )
            }
            if let rawResult {
                input = rawResult.image
                // Synthesize settings for unedited RAWs so the SDR output tonemap still
                // applies, then propagate as-shot WB so renderOffscreen uses the correct
                // reference.
                var settings = effectiveSettings ?? CameraRawSettings()
                settings.asShotNeutralTemperature = Double(rawResult.neutralTemperature)
                settings.asShotNeutralTint = Double(rawResult.neutralTint)
                settings.sourceHasHDRHeadroom = true
                effectiveSettings = settings
            } else {
                // Fallback to generic CIImage for unsupported RAW formats
                guard let ciImage = CIImage(contentsOf: sourceURL, options: [
                    .applyOrientationProperty: true,
                    .expandToHDR: true,
                    .toneMapHDRtoSDR: false
                ]) else {
                    throw RenderError.unreadableImage
                }
                input = downsampledForExport(ciImage, maxPixelSize: decodeMaxPixelSize)
            }
        } else {
            var options: [CIImageOption: Any] = [
                .applyOrientationProperty: true,
                .toneMapHDRtoSDR: false
            ]
            if (outputIsHDR || !sdrOutputUsesBaseRendition(of: cameraRaw))
                && FullScreenImageCache.usesAdaptiveHDRExpansion(for: sourceURL) {
                options[.expandToHDR] = true
            }
            let ciImage: CIImage
            if FullScreenImageCache.isJPEGXL(sourceURL),
               let jxl = FullScreenImageCache.loadJPEGXLCIImageWithOrientation(
                   from: sourceURL,
                   maxPixelSize: decodeMaxPixelSize
               ) {
                ciImage = jxl.image
            } else if let loaded = CIImage(contentsOf: sourceURL, options: options) {
                ciImage = loaded
            } else {
                throw RenderError.unreadableImage
            }
            input = downsampledForExport(ciImage, maxPixelSize: decodeMaxPixelSize)
        }

        let framed = FullScreenImageCache.orientedForEditing(
            input,
            fileOrientation: fileOrientation,
            displayOrientation: requestedOrientation
        )
        return ExportSource(
            image: framed.image,
            settings: effectiveSettings,
            pixelOrientation: framed.pixelOrientation
        )
    }

    /// Synchronous render used only by the Advanced Export loupe, whose renderer contract
    /// is synchronous. Every other export path uses `loadAndProcessAsync`.
    private static func loadAndProcess(
        from sourceURL: URL,
        cameraRaw: CameraRawSettings?,
        outputIsHDR: Bool,
        maximumOutputPixelSize: Int?
    ) throws -> CIImage {
        let source = try prepareExportSource(
            from: sourceURL,
            cameraRaw: cameraRaw,
            outputIsHDR: outputIsHDR,
            maximumOutputPixelSize: maximumOutputPixelSize
        )
        // Fail closed: a GPU failure must not fall back to a render that drops redactions.
        return try CameraRawApproximation.applyWithCropForOutput(
            to: source.image,
            settings: source.settings,
            exifOrientation: source.pixelOrientation,
            sourceURL: sourceURL
        )
    }

    /// Suspends on the offscreen render executor instead of blocking a cooperative thread
    /// with `queue.sync`, so edited grid thumbnails are not stalled behind an export render.
    /// Produces the same pixels as `applyWithCrop`; a cancelled render throws instead of
    /// returning the unedited input.
    private static func loadAndProcessAsync(
        from sourceURL: URL,
        cameraRaw: CameraRawSettings?,
        rawDecodeProfile: RAWDecodeProfile? = nil,
        outputIsHDR: Bool,
        orientationPolicy: ExportOrientationPolicy = .display,
        maximumOutputPixelSize: Int? = nil
    ) async throws -> CIImage {
        let source = try prepareExportSource(
            from: sourceURL,
            cameraRaw: cameraRaw,
            rawDecodeProfile: rawDecodeProfile,
            outputIsHDR: outputIsHDR,
            orientationPolicy: orientationPolicy,
            maximumOutputPixelSize: maximumOutputPixelSize
        )
        try Task.checkCancellation()
        // Fail closed: when the GPU render fails and the CIFilter fallback can't reproduce the
        // edit (masks, Anonymizer, watermarks), this throws `EditRenderRefusedError` before
        // anything is encoded.
        let processed = try await CameraRawApproximation.applyWithCropForOutputAsync(
            to: source.image,
            settings: source.settings,
            exifOrientation: source.pixelOrientation,
            sourceURL: sourceURL
        )
        try Task.checkCancellation()
        return processed
    }

    /// Margin kept above the requested output size when decoding at reduced scale, so
    /// decoder rounding never leaves the final `limitedForExport` short of the limit.
    private static func paddedDecodeSize(for maximumOutputPixelSize: Int) -> CGFloat {
        CGFloat(maximumOutputPixelSize) * 1.04 + 8
    }

    /// Longest-edge size (in the oriented, pre-crop frame) at which an export with a
    /// resolution limit may decode its source, or nil for a full-resolution decode.
    ///
    /// Accounts for the crop fraction so the cropped result still meets the limit, and
    /// matches the decoders' 1.5x threshold so marginal reductions are not resampled twice.
    /// Returns nil whenever an enabled effect is defined in source pixels and would look
    /// different at the reduced size (see `rendersResolutionIndependently`).
    static func exportDecodeMaxPixelSize(
        maximumOutputPixelSize: Int?,
        settings: CameraRawSettings?,
        orientation: Int,
        sourcePixelSize: CGSize?
    ) -> CGFloat? {
        guard let maximumOutputPixelSize, maximumOutputPixelSize > 0,
              let sourcePixelSize,
              sourcePixelSize.width > 0, sourcePixelSize.height > 0,
              sourcePixelSize.width.isFinite, sourcePixelSize.height.isFinite else { return nil }
        let nativeLongest = max(sourcePixelSize.width, sourcePixelSize.height)
        let target = FullScreenImageCache.cropAwareSourceMaxPixelSize(
            outputMaxPixelSize: paddedDecodeSize(for: maximumOutputPixelSize),
            settings: settings,
            exifOrientation: orientation,
            sourcePixelSize: sourcePixelSize
        )
        guard target.isFinite, target > 0, nativeLongest > target * 1.5 else { return nil }
        let nativeShort = min(sourcePixelSize.width, sourcePixelSize.height)
        guard rendersResolutionIndependently(
            settings,
            decodedShortSide: nativeShort * target / nativeLongest,
            fullShortSide: nativeShort
        ) else { return nil }
        return target
    }

    /// Whether every enabled effect in `settings` scales with the image, so rendering at
    /// a reduced size and resizing matches rendering at full size and resizing.
    ///
    /// Tone, color, HSL, LUTs, white balance, dehaze, crops, ellipse/linear/brush/AI masks,
    /// the Anonymizer and percent-sized watermarks are all pointwise or defined in
    /// normalized/short-side-relative units. These are not, and keep the full decode:
    /// - Sharpness: a one-source-pixel unsharp kernel.
    /// - Film grain, halation, bloom and edge blur: fixed source-pixel grain sizes and
    ///   absolute mip levels.
    /// - Clarity: its radius is `clamp(shortSide * 0.008, 8, 64)` px, proportional only
    ///   while both renders' short sides lie within 1000...8000 px.
    /// - Watermarks sized or margined in pixels: pixel units resolve against the source.
    static func rendersResolutionIndependently(
        _ settings: CameraRawSettings?,
        decodedShortSide: CGFloat,
        fullShortSide: CGFloat
    ) -> Bool {
        guard let settings else { return true }
        if let sharpness = settings.sharpness, sharpness != 0 { return false }
        if let film = settings.filmEmulation,
           (film.grain ?? 0) > 0 || (film.halation ?? 0) > 0
            || (film.bloom ?? 0) > 0 || (film.edgeBlur ?? 0) > 0 {
            return false
        }
        if let clarity = settings.clarity2012, clarity != 0,
           decodedShortSide < 1000 || fullShortSide > 8000 {
            return false
        }
        if settings.watermarkLayers?.contains(where: {
            $0.enabled && ($0.geometry.sizeUnit == .pixel || $0.geometry.marginUnit == .pixel)
        }) == true {
            return false
        }
        return true
    }

    /// True when an SDR output may start from an adaptive-HDR source's SDR base rendition:
    /// the settings change no pixels beyond geometry (crop/rotation), so nothing was tuned
    /// against Develop's expanded decode.
    static func sdrOutputUsesBaseRendition(of settings: CameraRawSettings?) -> Bool {
        guard let settings else { return true }
        return MetalEditPipeline.isIdentitySettings(settings)
    }

    private static func downsampledForExport(_ image: CIImage, maxPixelSize: CGFloat?) -> CIImage {
        guard let maxPixelSize else { return image }
        let extent = image.extent
        let longest = max(extent.width, extent.height)
        guard longest.isFinite, longest > maxPixelSize, maxPixelSize > 0 else { return image }
        // One uniform scale; the final `limitedForExport` does the integer sizing.
        let scale = maxPixelSize / longest
        let width = max(1, (extent.width * scale).rounded())
        let height = max(1, (extent.height * scale).rounded())
        return image
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: true)
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    // MARK: - Unified Render

    /// Closure type for copying metadata from a source image to a rendered destination.
    /// Callers pass `MetadataWriteEngine.copyMetadataToRenderedFile` so the
    /// renderer stays decoupled from the active write engine.
    typealias MetadataCopier = @Sendable (URL, URL) async throws -> Void

    /// Renders the image to the configured format. Returns the output URL.
    /// `metadataCopier` is required to populate IPTC/XMP/EXIF on the rendered file.
    @discardableResult
    @concurrent
    static func render(
        from sourceURL: URL,
        cameraRaw: CameraRawSettings?,
        isHDR: Bool,
        outputFolder: URL,
        configuration: AdvancedExportConfiguration? = nil,
        outputFilenameSuffix: String = "",
        collisionPolicy: OutputCollisionPolicy = .replaceExisting,
        metadataCopier: MetadataCopier? = nil,
        reservationOwner: ExportOutputReservationOwner? = nil
    ) async throws -> URL {
        let owner = reservationOwner ?? ExportOutputReservationOwner()
        defer { withExtendedLifetime(owner) {} }
        let maximumPixelSize = (configuration?.resolutionLimit ?? currentResolutionLimit)
            .maximumPixelSize
        let processed = try await loadAndProcessAsync(
            from: sourceURL,
            cameraRaw: cameraRaw,
            outputIsHDR: isHDR,
            maximumOutputPixelSize: maximumPixelSize
        )
        let output = limitedForExport(processed, maximumPixelSize: maximumPixelSize)

        let destURL: URL
        if isHDR {
            destURL = try await renderHDRFormat(
                output,
                sourceURL: sourceURL,
                outputFolder: outputFolder,
                configuration: configuration,
                outputFilenameSuffix: outputFilenameSuffix,
                collisionPolicy: collisionPolicy,
                reservationOwner: owner
            )
        } else {
            destURL = try await renderSDRFormat(
                output,
                sourceURL: sourceURL,
                outputFolder: outputFolder,
                configuration: configuration,
                outputFilenameSuffix: outputFilenameSuffix,
                collisionPolicy: collisionPolicy,
                renderRedacts: cameraRaw?.hasActiveRedaction == true,
                reservationOwner: owner
            )
        }
        if let metadataCopier {
            do {
                try await metadataCopier(sourceURL, destURL)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                editedRendererLog.error(
                    "metadataCopier failed for \(sourceURL.lastPathComponent, privacy: .private(mask: .hash)) → \(destURL.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)"
                )
                throw error
            }
        }
        return destURL
    }

    /// Produces the two inputs needed by Advanced Export without touching the user's
    /// destination: an uncompressed, developed reference and a real encoded artifact.
    /// The artifact is full resolution so its file size and compression behavior match
    /// the final export; only the in-memory reference is reduced for display.
    /// Develops and resolution-limits a source photo once so Advanced Export previews and
    /// loupes can reuse the rendered pixels across format/quality/gamut changes without
    /// re-demosaicing RAW files from disk.
    @concurrent
    static func developAdvancedOutput(
        from sourceURL: URL,
        cameraRaw: CameraRawSettings?,
        isHDR: Bool,
        maximumPixelSize: Int?
    ) async throws -> CIImage {
        let processed = try await loadAndProcessAsync(
            from: sourceURL,
            cameraRaw: cameraRaw,
            outputIsHDR: isHDR,
            maximumOutputPixelSize: maximumPixelSize
        )
        return limitedForExport(processed, maximumPixelSize: maximumPixelSize)
    }

    @concurrent
    static func renderAdvancedPreview(
        from sourceURL: URL,
        cameraRaw: CameraRawSettings?,
        isHDR: Bool,
        configuration: AdvancedExportConfiguration,
        outputFolder: URL,
        maxReferencePixelSize: CGFloat,
        cachedReferenceImage: CGImage? = nil,
        predevelopedOutput: CIImage? = nil,
        reservationOwner: ExportOutputReservationOwner? = nil
    ) async throws -> AdvancedExportRenderedArtifact {
        let owner = reservationOwner ?? ExportOutputReservationOwner()
        defer { withExtendedLifetime(owner) {} }
        let maximumPixelSize = configuration.resolutionLimit.maximumPixelSize
        let output: CIImage
        if let predevelopedOutput {
            output = predevelopedOutput
        } else {
            output = try await developAdvancedOutput(
                from: sourceURL,
                cameraRaw: cameraRaw,
                isHDR: isHDR,
                maximumPixelSize: maximumPixelSize
            )
        }
        let reference: CGImage
        if let cachedReferenceImage {
            reference = cachedReferenceImage
        } else {
            reference = try makeReferencePreview(
                from: output,
                isHDR: isHDR,
                configuration: configuration,
                maxPixelSize: maxReferencePixelSize
            )
        }

        let outputURL: URL
        if isHDR {
            outputURL = try await renderHDRFormat(
                output,
                sourceURL: sourceURL,
                outputFolder: outputFolder,
                configuration: configuration,
                reservationOwner: owner
            )
        } else {
            outputURL = try await renderSDRFormat(
                output,
                sourceURL: sourceURL,
                outputFolder: outputFolder,
                configuration: configuration,
                renderRedacts: cameraRaw?.hasActiveRedaction == true,
                reservationOwner: owner
            )
        }
        return AdvancedExportRenderedArtifact(
            referenceImage: reference,
            outputURL: outputURL,
            pixelWidth: Int(output.extent.width.rounded()),
            pixelHeight: Int(output.extent.height.rounded())
        )
    }

    /// Returns a source-accurate crop for the Advanced Export loupe. The crop is
    /// rendered at one source pixel per output pixel after applying the resolution cap.
    static func makeAdvancedReferenceLoupe(
        from sourceURL: URL,
        cameraRaw: CameraRawSettings?,
        isHDR: Bool,
        configuration: AdvancedExportConfiguration,
        normalizedPoint: CGPoint,
        pixelSize: Int
    ) throws -> CGImage {
        let maximumPixelSize = configuration.resolutionLimit.maximumPixelSize
        let processed = try loadAndProcess(
            from: sourceURL,
            cameraRaw: cameraRaw,
            outputIsHDR: isHDR,
            maximumOutputPixelSize: maximumPixelSize
        )
        let output = limitedForExport(processed, maximumPixelSize: maximumPixelSize)
        return try makeLoupeCrop(
            from: output,
            isHDR: isHDR,
            configuration: configuration,
            normalizedPoint: normalizedPoint,
            pixelSize: pixelSize
        )
    }

    static func makeLoupeCrop(
        from image: CIImage,
        isHDR: Bool,
        configuration: AdvancedExportConfiguration,
        normalizedPoint: CGPoint,
        pixelSize: Int
    ) throws -> CGImage {
        guard let cropRect = ImageInspectionGeometry.centeredPixelCropRect(
            in: image.extent,
            normalizedDisplayPoint: normalizedPoint,
            pixelSize: pixelSize,
            extentOrigin: .bottomLeft
        ) else {
            throw RenderError.encodeFailed
        }
        let colorSpace = isHDR
            ? configuration.hdrGamut.hdrLinearColorSpace
            : configuration.sdrGamut.sdrColorSpace
        let format: CIFormat = isHDR ? .RGBAh : .RGBA8

        guard let crop = CameraRawApproximation.ciContext.createCGImage(
            image,
            from: cropRect,
            format: format,
            colorSpace: colorSpace
        ) else {
            throw RenderError.encodeFailed
        }
        return crop
    }

    private static var currentResolutionLimit: ExportResolutionLimit {
        let stored = AppDefaults.store.string(forKey: UserDefaultsKeys.exportResolutionLimit)
        return ExportResolutionLimit(rawValue: stored ?? "") ?? .original
    }

    static func limitedForExport(
        _ image: CIImage,
        maximumPixelSize: Int?
    ) -> CIImage {
        guard let maximumPixelSize else { return image }
        let extent = image.extent
        let longestEdge = max(extent.width, extent.height)
        guard longestEdge > CGFloat(maximumPixelSize),
              longestEdge.isFinite,
              extent.width > 0,
              extent.height > 0 else {
            return image
        }

        let normalized = image.transformed(
            by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
        )
        let scale = CGFloat(maximumPixelSize) / longestEdge
        let width = max(1, (extent.width * scale).rounded())
        let height = max(1, (extent.height * scale).rounded())
        // Clamp first: when a side rounds up, the last row/column would otherwise sample
        // transparent pixels and encode as a dark edge line. High-quality downsampling
        // avoids moiré on large single-step reductions (e.g. 6000 → 1600 px).
        return normalized
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: true)
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    private static func makeReferencePreview(
        from image: CIImage,
        isHDR: Bool,
        configuration: AdvancedExportConfiguration,
        maxPixelSize: CGFloat
    ) throws -> CGImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0,
              extent.width.isFinite, extent.height.isFinite else {
            throw RenderError.encodeFailed
        }

        let normalized = image.transformed(
            by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
        )
        let longestEdge = max(extent.width, extent.height)
        let scale = min(1, maxPixelSize / longestEdge)
        let preview = scale < 1
            ? normalized.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            : normalized
        let colorSpace = isHDR
            ? configuration.hdrGamut.hdrLinearColorSpace
            : configuration.sdrGamut.sdrColorSpace
        let format: CIFormat = isHDR ? .RGBAh : .RGBA8

        guard let cgImage = CameraRawApproximation.ciContext.createCGImage(
            preview,
            from: preview.extent,
            format: format,
            colorSpace: colorSpace
        ) else {
            throw RenderError.encodeFailed
        }
        return cgImage
    }

    // MARK: - SDR Encoding

    private static func renderSDRFormat(
        _ ciImage: CIImage,
        sourceURL: URL,
        outputFolder: URL,
        configuration: AdvancedExportConfiguration? = nil,
        outputFilenameSuffix: String = "",
        collisionPolicy: OutputCollisionPolicy = .replaceExisting,
        renderRedacts: Bool = false,
        reservationOwner: ExportOutputReservationOwner
    ) async throws -> URL {
        let format = configuration?.sdrFormat
            ?? ExportFormatSDR(rawValue: AppDefaults.store.string(forKey: UserDefaultsKeys.exportFormatSDR) ?? "")
            ?? .jpeg
        let quality = configuration?.sdrQuality
            ?? (AppDefaults.store.object(forKey: UserDefaultsKeys.exportQualitySDR) as? Double)
            ?? 0.92
        let gamut = configuration?.sdrGamut
            ?? TargetColorGamut(rawValue: AppDefaults.store.string(forKey: UserDefaultsKeys.exportColorGamutSDR) ?? "")
            ?? .sRGB

        let destURL = try reservationOwner.reserveOutput(for: sourceURL, in: outputFolder,
            extension: format.fileExtension, filenameSuffix: outputFilenameSuffix,
            collisionPolicy: collisionPolicy)
        let colorSpace = gamut.sdrColorSpace
        let ctx = CameraRawApproximation.ciContext

        switch format {
        case .jpeg:
            try writeJPEGWithSourceProperties(
                ciImage: ciImage,
                sourceURL: sourceURL,
                destURL: destURL,
                colorSpace: colorSpace,
                quality: quality,
                ctx: ctx,
                renderRedacts: renderRedacts
            )

        case .png:
            guard let data = ctx.pngRepresentation(of: ciImage, format: .RGBA8, colorSpace: colorSpace, options: [:]) else {
                throw RenderError.encodeFailed
            }
            try data.write(to: destURL, options: .atomic)

        case .tiff:
            guard let cgImage = ctx.createCGImage(ciImage, from: ciImage.extent, format: .RGBA8, colorSpace: colorSpace) else {
                throw RenderError.encodeFailed
            }
            try writeTIFF(
                cgImage: cgImage,
                to: destURL,
                compression: configuration?.tiffCompression
            )

        case .heic:
            guard let data = ctx.heifRepresentation(of: ciImage, format: .RGBA8, colorSpace: colorSpace, options: [
                CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality
            ]) else {
                throw RenderError.encodeFailed
            }
            try data.write(to: destURL, options: .atomic)

        case .avif:
            try writeAVIF(
                ciImage: ciImage,
                destURL: destURL,
                colorSpace: colorSpace,
                quality: quality,
                isHDR: false,
                ctx: ctx
            )

        case .avifFFmpeg:
            try await encodeAVIFViaFFmpeg(
                ciImage,
                to: destURL,
                quality: quality,
                isHDR: false,
                gamut: gamut
            )

        case .jxl:
            try await encodeJXLViaFFmpeg(
                ciImage,
                to: destURL,
                quality: quality,
                isHDR: false,
                gamut: gamut
            )
        }

        return destURL
    }

    /// Write the rendered CIImage as a JPEG with EXIF/TIFF/IPTC/GPS segments copied from
    /// the source. `CIContext.jpegRepresentation` produces a JPEG with no APP1 segment, so
    /// downstream metadata libraries (SwiftExif) fail with `segmentNotFound` when they try
    /// to read it. Routing through `CGImageDestination` and seeding it with the source's
    /// ImageIO properties gives the JPEG a parseable metadata structure. The `metadataCopier`
    /// step (SwiftExif) then merges in the source's full IPTC/XMP and strips CRS / IFD1 /
    /// orientation. XMP is intentionally left to the copier; ImageIO doesn't expose XMP via
    /// the property dict (it lives behind a separate `CGImageMetadata` API) and SwiftExif
    /// is the authoritative writer for XMP namespaces we care about.
    private static func writeJPEGWithSourceProperties(
        ciImage: CIImage,
        sourceURL: URL,
        destURL: URL,
        colorSpace: CGColorSpace,
        quality: Double,
        ctx: CIContext,
        renderRedacts: Bool = false
    ) throws {
        guard let cgImage = ctx.createCGImage(ciImage, from: ciImage.extent, format: .RGBA8, colorSpace: colorSpace) else {
            throw RenderError.encodeFailed
        }

        var properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
            // Pixels are already upright after CIRAWFilter + applyOrientationProperty.
            kCGImagePropertyOrientation: 1
        ]
        if let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
           let sourceProps = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            var metadataKeys: [CFString] = [
                kCGImagePropertyExifDictionary,
                kCGImagePropertyTIFFDictionary,
                kCGImagePropertyIPTCDictionary,
                kCGImagePropertyGPSDictionary,
                kCGImagePropertyExifAuxDictionary
            ]
            if !renderRedacts {
                metadataKeys.append(kCGImagePropertyMakerAppleDictionary)
            }
            for key in metadataKeys {
                if let value = sourceProps[key] {
                    properties[key] = value
                }
            }
            // Strip vendor MakerNote before initial write when redacting so an unredacted
            // embedded preview cannot survive even if the downstream metadata copier fails.
            if renderRedacts,
               var exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
                exif.removeValue(forKey: kCGImagePropertyExifMakerNote)
                properties[kCGImagePropertyExifDictionary] = exif
            }
            // The rendered pixels are upright; a copied TIFF Orientation must not
            // contradict the top-level value above.
            if var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
               tiff[kCGImagePropertyTIFFOrientation] != nil {
                tiff[kCGImagePropertyTIFFOrientation] = 1
                properties[kCGImagePropertyTIFFDictionary] = tiff
            }
        }

        try writeAtomically(to: destURL) { stagedURL in
            guard let dest = CGImageDestinationCreateWithURL(stagedURL as CFURL, "public.jpeg" as CFString, 1, nil) else {
                throw RenderError.encodeFailed
            }
            CGImageDestinationAddImage(dest, cgImage, properties as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                throw RenderError.encodeFailed
            }
        }
    }

    // MARK: - HDR Encoding

    private static func renderHDRFormat(
        _ ciImage: CIImage,
        sourceURL: URL,
        outputFolder: URL,
        configuration: AdvancedExportConfiguration? = nil,
        outputFilenameSuffix: String = "",
        collisionPolicy: OutputCollisionPolicy = .replaceExisting,
        reservationOwner: ExportOutputReservationOwner
    ) async throws -> URL {
        let format = configuration?.hdrFormat
            ?? ExportFormatHDR(rawValue: AppDefaults.store.string(forKey: UserDefaultsKeys.exportFormatHDR) ?? "")
            ?? .jxl
        let quality = configuration?.hdrQuality
            ?? (AppDefaults.store.object(forKey: UserDefaultsKeys.exportQualityHDR) as? Double)
            ?? 0.92
        let gamut = configuration?.hdrGamut
            ?? TargetColorGamut(rawValue: AppDefaults.store.string(forKey: UserDefaultsKeys.exportColorGamutHDR) ?? "")
            ?? .displayP3

        let destURL = try reservationOwner.reserveOutput(for: sourceURL, in: outputFolder,
            extension: format.fileExtension, filenameSuffix: outputFilenameSuffix,
            collisionPolicy: collisionPolicy)
        let hdrColorSpace = gamut.hdrHLGColorSpace
        let ctx = CameraRawApproximation.ciContext

        switch format {
        case .jpegGainMap:
            try writeHDRGainMapJPEG(
                hdrImage: ciImage,
                destURL: destURL,
                colorSpace: gamut.hdrLinearColorSpace,
                quality: quality,
                ctx: ctx
            )

        case .heic10bit:
            let data = try ctx.heif10Representation(of: ciImage, colorSpace: hdrColorSpace, options: [
                CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality
            ])
            try data.write(to: destURL, options: .atomic)

        case .avif10bit:
            try writeAVIF(
                ciImage: ciImage,
                destURL: destURL,
                colorSpace: hdrColorSpace,
                quality: quality,
                isHDR: true,
                ctx: ctx
            )

        case .avifFFmpeg10bit:
            try await encodeAVIFViaFFmpeg(
                ciImage,
                to: destURL,
                quality: quality,
                isHDR: true,
                gamut: gamut
            )

        case .jxl:
            try await encodeJXLViaFFmpeg(
                ciImage,
                to: destURL,
                quality: quality,
                isHDR: true,
                gamut: gamut
            )

        case .tiff16bit:
            // Half-float linear preserves HDR values >1.0 without needing OETF application
            let linearP3 = gamut.hdrLinearColorSpace
            guard let cgImage = ctx.createCGImage(ciImage, from: ciImage.extent, format: .RGBAh, colorSpace: linearP3) else {
                throw RenderError.encodeFailed
            }
            try writeTIFF(
                cgImage: cgImage,
                to: destURL,
                compression: configuration?.tiffCompression
            )

        case .png16bit:
            // PNG is integer-only; use HLG for best-effort HDR (viewer support varies)
            guard let data = ctx.pngRepresentation(of: ciImage, format: .RGBA16, colorSpace: hdrColorSpace, options: [:]) else {
                throw RenderError.encodeFailed
            }
            try data.write(to: destURL, options: .atomic)
        }

        return destURL
    }

    /// Author a standards-based Adaptive HDR JPEG.
    ///
    /// ImageIO derives a backward-compatible SDR base and an ISO gain map from the
    /// rendered HDR image. The normal post-render metadata merge then adds the source's
    /// EXIF/IPTC/XMP while preserving the JPEG's gain-map segments.
    static func writeHDRGainMapJPEG(
        hdrImage: CIImage,
        destURL: URL,
        colorSpace: CGColorSpace,
        quality: Double,
        ctx: CIContext
    ) throws {
        let extent = hdrImage.extent
        guard extent.width > 0, extent.height > 0 else {
            throw RenderError.encodeFailed
        }

        let measuredHeadroom = max(
            1,
            CameraRawApproximation.contentHeadroom(of: hdrImage, extent: extent)
        )
        // Images returned by the Metal edit pipeline contain extended-range pixels but
        // have no source headroom metadata. Materialize a half-float, extended-linear
        // CGImage and stamp its measured headroom before asking ImageIO to generate the
        // SDR base and ISO gain map.
        guard let renderedHDR = ctx.createCGImage(
            hdrImage,
            from: extent,
            format: .RGBAh,
            colorSpace: colorSpace
        ) else {
            throw RenderError.encodeFailed
        }
        let headroomTaggedCG = CGImageCreateCopyWithContentHeadroom(
            measuredHeadroom,
            renderedHDR
        ) ?? renderedHDR
        try writeAtomically(to: destURL) { stagedURL in
            guard let destination = CGImageDestinationCreateWithURL(
                stagedURL as CFURL,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            ) else {
                throw RenderError.encodeFailed
            }

            let properties: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: quality,
                kCGImagePropertyOrientation: 1,
                kCGImageDestinationEncodeRequest: kCGImageDestinationEncodeToISOGainmap,
                kCGImageDestinationEncodeRequestOptions: [
                    kCGImageDestinationEncodeBaseIsSDR: false
                ]
            ]
            CGImageDestinationAddImage(
                destination,
                headroomTaggedCG,
                properties as CFDictionary
            )
            guard CGImageDestinationFinalize(destination) else {
                throw RenderError.encodeFailed
            }
        }
    }

    // MARK: - AVIF Encoding

    /// Encode AVIF directly through macOS Image I/O.
    ///
    /// An 8-bit CGImage produces an SDR AVIF with the requested ICC profile. A half-float
    /// CGImage in an HLG color space makes Image I/O select a 10-bit AV1 payload and retain
    /// the HDR transfer function, color primaries, and content headroom.
    static func writeAVIF(
        ciImage: CIImage,
        destURL: URL,
        colorSpace: CGColorSpace,
        quality: Double,
        isHDR: Bool,
        ctx: CIContext
    ) throws {
        let extent = ciImage.extent
        guard extent.width > 0, extent.height > 0,
              extent.width.isFinite, extent.height.isFinite,
              let cgImage = ctx.createCGImage(
                  ciImage,
                  from: extent,
                  format: isHDR ? .RGBAh : .RGBA8,
                  colorSpace: colorSpace
              ) else {
            throw RenderError.encodeFailed
        }

        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: min(1, max(0, quality)),
            // The render pipeline has already applied the source orientation.
            kCGImagePropertyOrientation: 1
        ]
        try writeAtomically(to: destURL) { stagedURL in
            guard let destination = CGImageDestinationCreateWithURL(
                stagedURL as CFURL,
                "public.avif" as CFString,
                1,
                nil
            ) else {
                throw RenderError.encodeFailed
            }
            CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                throw RenderError.encodeFailed
            }
        }
    }

    /// Render to a lossless intermediate, then encode AVIF with FFmpeg/libaom.
    /// HDR uses a 16-bit HLG PNG; SDR uses an 8-bit TIFF.
    private static func encodeAVIFViaFFmpeg(
        _ ciImage: CIImage,
        to destURL: URL,
        quality: Double,
        isHDR: Bool,
        gamut: TargetColorGamut
    ) async throws {
        let ctx = CameraRawApproximation.ciContext
        let tempDir = FileManager.default.temporaryDirectory

        if isHDR {
            let tempPNG = tempDir
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("png")
            defer { try? FileManager.default.removeItem(at: tempPNG) }

            guard let pngData = ctx.pngRepresentation(
                of: ciImage,
                format: .RGBA16,
                colorSpace: gamut.hdrHLGColorSpace,
                options: [:]
            ) else {
                throw RenderError.encodeFailed
            }
            try pngData.write(to: tempPNG, options: .atomic)
            try await writeAtomicallyAsync(to: destURL) { stagedURL in
                try await FFmpegService.encodeAVIF(
                    input: tempPNG.path,
                    output: stagedURL.path,
                    quality: quality,
                    isHDR: true,
                    gamut: gamut
                )
            }
        } else {
            let tempTIFF = tempDir
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("tiff")
            defer { try? FileManager.default.removeItem(at: tempTIFF) }

            // AV1 has no Adobe RGB primaries code: render Adobe RGB as Display P3 (the
            // nclx tag FFmpegService writes for it) so the pixels match their tag.
            let intermediateGamut: TargetColorGamut = gamut == .adobeRGB ? .displayP3 : gamut
            guard let cgImage = ctx.createCGImage(
                ciImage,
                from: ciImage.extent,
                format: .RGBA8,
                colorSpace: intermediateGamut.sdrColorSpace
            ) else {
                throw RenderError.encodeFailed
            }
            try writeTIFF(cgImage: cgImage, to: tempTIFF, compression: TIFFCompression.none)
            try await writeAtomicallyAsync(to: destURL) { stagedURL in
                try await FFmpegService.encodeAVIF(
                    input: tempTIFF.path,
                    output: stagedURL.path,
                    quality: quality,
                    isHDR: false,
                    gamut: gamut
                )
            }
        }
    }

    // MARK: - JPEG XL Encoding

    /// Render to a temporary intermediate, then transcode to JPEG XL with FFmpeg.
    /// HDR uses a 16-bit HLG PNG; SDR uses an 8-bit TIFF.
    private static func encodeJXLViaFFmpeg(
        _ ciImage: CIImage,
        to destURL: URL,
        quality: Double,
        isHDR: Bool,
        gamut: TargetColorGamut
    ) async throws {
        let ctx = CameraRawApproximation.ciContext
        let tempDir = FileManager.default.temporaryDirectory

        if isHDR {
            let tempPNG = tempDir.appendingPathComponent(UUID().uuidString).appendingPathExtension("png")
            defer { try? FileManager.default.removeItem(at: tempPNG) }

            let hdrColorSpace = gamut.hdrHLGColorSpace
            guard let pngData = ctx.pngRepresentation(of: ciImage, format: .RGBA16, colorSpace: hdrColorSpace, options: [:]) else {
                throw RenderError.encodeFailed
            }
            try pngData.write(to: tempPNG, options: .atomic)
            try await writeAtomicallyAsync(to: destURL) { stagedURL in
                try await FFmpegService.encodeJXL(
                    input: tempPNG.path,
                    output: stagedURL.path,
                    quality: quality,
                    isHDR: true,
                    gamut: gamut
                )
            }
        } else {
            let tempTIFF = tempDir.appendingPathComponent(UUID().uuidString).appendingPathExtension("tiff")
            defer { try? FileManager.default.removeItem(at: tempTIFF) }

            let colorSpace = gamut.sdrColorSpace
            guard let cgImage = ctx.createCGImage(ciImage, from: ciImage.extent, format: .RGBA8, colorSpace: colorSpace) else {
                throw RenderError.encodeFailed
            }
            try writeTIFF(cgImage: cgImage, to: tempTIFF, compression: TIFFCompression.none)
            try await writeAtomicallyAsync(to: destURL) { stagedURL in
                try await FFmpegService.encodeJXL(
                    input: tempTIFF.path,
                    output: stagedURL.path,
                    quality: quality,
                    isHDR: false,
                    gamut: gamut
                )
            }
        }
    }

    /// Encode a 16-bit-per-channel JPEG XL from a 16-bit PNG intermediate. Unlike the
    /// ordinary SDR JPEG XL export path, this never quantizes the rendered pixels to 8-bit.
    private static func encode16BitJXL(
        _ ciImage: CIImage,
        to destURL: URL,
        quality: Double,
        colorSpace: CGColorSpace
    ) async throws {
        let ctx = CameraRawApproximation.ciContext
        let tempPNG = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("png")
        defer { try? FileManager.default.removeItem(at: tempPNG) }

        guard let pngData = ctx.pngRepresentation(
            of: ciImage,
            format: .RGBA16,
            colorSpace: colorSpace,
            options: [:]
        ) else {
            throw RenderError.encodeFailed
        }
        try pngData.write(to: tempPNG, options: .atomic)
        try await writeAtomicallyAsync(to: destURL) { stagedURL in
            try await FFmpegService.encodeJXL(
                input: tempPNG.path,
                output: stagedURL.path,
                quality: quality,
                isHDR: true,
                force16Bit: true
            )
        }
    }

    // MARK: - TIFF Writer

    private static func writeTIFF(
        cgImage: CGImage,
        to url: URL,
        compression requestedCompression: TIFFCompression? = nil
    ) throws {
        let compression: TIFFCompression
        if let requestedCompression {
            compression = requestedCompression
        } else {
            let compressionRaw = AppDefaults.store.string(
                forKey: UserDefaultsKeys.exportTIFFCompression
            ) ?? "lzw"
            compression = TIFFCompression(rawValue: compressionRaw) ?? .lzw
        }

        var properties: [CFString: Any] = [:]
        var tiffProperties: [CFString: Any] = [:]

        switch compression {
        case .none:
            tiffProperties[kCGImagePropertyTIFFCompression] = 1
        case .lzw:
            tiffProperties[kCGImagePropertyTIFFCompression] = 5
        case .zip:
            tiffProperties[kCGImagePropertyTIFFCompression] = 8
        }

        properties[kCGImagePropertyTIFFDictionary] = tiffProperties

        try writeAtomically(to: url) { stagedURL in
            guard let dest = CGImageDestinationCreateWithURL(stagedURL as CFURL, UTType.tiff.identifier as CFString, 1, nil) else {
                throw RenderError.encodeFailed
            }
            CGImageDestinationAddImage(dest, cgImage, properties as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                throw RenderError.encodeFailed
            }
        }
    }

    // MARK: - Atomic Staging

    private static func makeStagingURL(for destURL: URL) -> URL {
        let ext = destURL.pathExtension
        let stem = ".\(destURL.deletingPathExtension().lastPathComponent).\(UUID().uuidString.prefix(8)).tmp"
        let base = destURL.deletingLastPathComponent().appendingPathComponent(stem)
        return ext.isEmpty ? base : base.appendingPathExtension(ext)
    }

    private static func promoteStagedFile(_ stagedURL: URL, to destURL: URL) throws {
        if Darwin.rename(stagedURL.path, destURL.path) != 0 {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSFilePathErrorKey: destURL.path]
            )
        }
    }

    private static func writeAtomically(to destURL: URL, _ write: (URL) throws -> Void) throws {
        let stagedURL = makeStagingURL(for: destURL)
        defer { try? FileManager.default.removeItem(at: stagedURL) }
        try write(stagedURL)
        try promoteStagedFile(stagedURL, to: destURL)
    }

    private static func writeAtomicallyAsync(
        to destURL: URL,
        _ write: (URL) async throws -> Void
    ) async throws {
        let stagedURL = makeStagingURL(for: destURL)
        defer { try? FileManager.default.removeItem(at: stagedURL) }
        try await write(stagedURL)
        try promoteStagedFile(stagedURL, to: destURL)
    }

    // MARK: - Output Folder Naming

    /// Returns a format-aware subfolder name like "Signed_JPEG" or "Edited_HEIC_10bit".
    /// - Parameter sdrFormat: the SDR format actually being written, when it is not the
    ///   configured Export format (e.g. Save As PNG). Takes precedence over `configuration`.
    static func formatFolderName(
        prefix: String,
        isHDR: Bool,
        configuration: AdvancedExportConfiguration? = nil,
        sdrFormat: ExportFormatSDR? = nil
    ) -> String {
        let formatName: String
        if isHDR {
            let format = configuration?.hdrFormat
                ?? ExportFormatHDR(
                    rawValue: AppDefaults.store.string(
                        forKey: UserDefaultsKeys.exportFormatHDR
                    ) ?? ""
                )
                ?? .jxl
            formatName = switch format {
            case .jpegGainMap: "JPEG_HDR_Gain_Map"
            case .heic10bit: "HEIC_10bit"
            case .avif10bit: "AVIF_10bit"
            case .avifFFmpeg10bit: "AVIF_FFmpeg_10bit"
            case .jxl: "JPEG_XL"
            case .tiff16bit: "TIFF_16bit"
            case .png16bit: "PNG_16bit"
            }
        } else {
            let format = sdrFormat
                ?? configuration?.sdrFormat
                ?? ExportFormatSDR(
                    rawValue: AppDefaults.store.string(
                        forKey: UserDefaultsKeys.exportFormatSDR
                    ) ?? ""
                )
                ?? .jpeg
            formatName = switch format {
            case .jpeg: "JPEG"
            case .png: "PNG"
            case .tiff: "TIFF"
            case .heic: "HEIC"
            case .avif: "AVIF"
            case .avifFFmpeg: "AVIF_FFmpeg"
            case .jxl: "JPEG_XL"
            }
        }
        return "\(prefix)_\(formatName)"
    }

    /// The user's configured export location mode, read live from `UserDefaults`.
    /// Read directly (not via a `SettingsViewModel` instance) so changes take effect
    /// without an app restart — matching the convention used by `formatFolderName`.
    static var currentLocationMode: ExportLocationMode {
        ExportLocationMode(rawValue: AppDefaults.store.string(forKey: UserDefaultsKeys.exportLocationMode) ?? "") ?? .formatSubfolder
    }

    /// Which Develop edit versions should be exported by default, read live from `UserDefaults`.
    static var currentEditVersionsMode: ExportEditVersionsMode {
        ExportEditVersionsMode(rawValue: AppDefaults.store.string(forKey: UserDefaultsKeys.exportEditVersionsMode) ?? "") ?? .allVersions
    }

    /// The folder chosen for `.specificFolder` exports. The bookmark is kept when it can't
    /// resolve right now (e.g. an unmounted external drive) so it comes back with the drive.
    /// A bookmark follows its folder into the Trash; a trashed folder counts as unset, so the
    /// next export asks instead of writing files that emptying the Trash would delete.
    static var specificExportFolderURL: URL? {
        guard let url = RAWArchiveService.resolveBookmark(
            key: UserDefaultsKeys.exportSpecificFolderBookmark,
            removeOnFailure: false
        ), !isInTrash(url) else { return nil }
        return url
    }

    static func isInTrash(_ url: URL) -> Bool {
        url.standardizedFileURL.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }

    /// Resolves the destination folder for a single exported file based on the user's
    /// configured `ExportLocationMode` (read live from `UserDefaults`).
    /// - Parameters:
    ///   - rootFolder: the source folder the export was initiated from.
    ///   - formatPrefix: prefix used for `.formatSubfolder` naming (e.g. "Signed", "Edited").
    ///   - askedFolder: the folder resolved once per batch for `.askOnSave` / `.specificFolder`
    ///     (see `ExportDestinationPrompt`).
    ///   - sdrFormat: overrides the configured SDR format for `.formatSubfolder` naming.
    static func resolveOutputFolder(
        sourceURL: URL,
        rootFolder: URL,
        isHDR: Bool,
        formatPrefix: String,
        askedFolder: URL?,
        configuration: AdvancedExportConfiguration? = nil,
        sdrFormat: ExportFormatSDR? = nil
    ) -> URL {
        switch configuration?.locationMode ?? currentLocationMode {
        case .sameAsOriginal:
            return sourceURL.deletingLastPathComponent()
        case .customSubfolder:
            let customName = configuration?.customSubfolderName
                ?? AppDefaults.store.string(
                    forKey: UserDefaultsKeys.exportCustomSubfolderName
                )
                ?? "Exports"
            return customSubfolder(in: rootFolder, name: customName)
        case .formatSubfolder:
            return rootFolder.appendingPathComponent(
                formatFolderName(
                    prefix: formatPrefix,
                    isHDR: isHDR,
                    configuration: configuration,
                    sdrFormat: sdrFormat
                ),
                isDirectory: true
            )
        case .askOnSave:
            return askedFolder ?? rootFolder
        case .specificFolder:
            return askedFolder ?? specificExportFolderURL ?? rootFolder
        }
    }

    /// Resolves the `.customSubfolder` destination from a user-entered name, extracted
    /// as a pure function so the path-containment guard is unit-testable.
    ///
    /// The Settings UI offers a single "Sub-folder Name" field, so the destination must
    /// stay inside the source folder. A name is taken verbatim (nested names like
    /// `Edited/2026` are honored) *unless* it resolves outside `rootFolder` — e.g.
    /// `../..`, an absolute path, or a name that climbs out via `..`. Such names would
    /// otherwise silently write exports over unrelated files outside the source folder,
    /// so they fall back to a safe `Exports` sub-folder. An empty name also defaults to
    /// `Exports`.
    /// False when `customSubfolder` would ignore `name` and use `Exports` instead, so
    /// Settings can say so rather than show a name that isn't used.
    static func isUsableSubfolderName(_ name: String) -> Bool {
        let root = URL(fileURLWithPath: "/photo-agent-subfolder-check", isDirectory: true)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return customSubfolder(in: root, name: trimmed)
            == root.appendingPathComponent(trimmed, isDirectory: true).standardizedFileURL
    }

    static func customSubfolder(in rootFolder: URL, name: String) -> URL {
        let safeDefault = rootFolder.appendingPathComponent("Exports", isDirectory: true)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return safeDefault }

        // An absolute path escapes immediately; reject before it replaces rootFolder.
        guard !trimmed.hasPrefix("/") else { return safeDefault }

        // `standardizedFileURL` resolves `.`/`..` lexically (no disk access), so an
        // escaping name collapses to a path outside rootFolder that the prefix check
        // below catches.
        let candidate = rootFolder.appendingPathComponent(trimmed, isDirectory: true).standardizedFileURL
        let root = rootFolder.standardizedFileURL
        guard candidate.path.hasPrefix(root.path + "/") else { return safeDefault }
        return candidate
    }

    // MARK: - Output URL

    static func outputURL(
        for sourceURL: URL,
        in outputFolder: URL,
        extension ext: String,
        filenameSuffix: String = ""
    ) -> URL {
        let base = sourceURL.deletingPathExtension().lastPathComponent + filenameSuffix
        return outputFolder
            .appendingPathComponent(base)
            .appendingPathExtension(ext)
    }

    /// A metadata-copy check is too late: pixel encoders may already have replaced
    /// the source by then. Reject known lexical, symlink and hard-link aliases before
    /// invoking any encoder, while allowing replacement of independent output files.
    static func requireDistinctDestination(_ destination: URL, from source: URL) throws {
        let original = source.standardizedFileURL.resolvingSymlinksInPath()
        let output = destination.standardizedFileURL.resolvingSymlinksInPath()
        guard original.path != output.path else { throw RenderError.sourceDestinationAlias }
        let manager = FileManager.default
        // New numbered outputs have no inode to alias. Probe the destination first
        // so the usual fresh-output path does not fetch source attributes again.
        if let outputAttributes = try? manager.attributesOfItem(atPath: output.path),
           let sourceAttributes = try? manager.attributesOfItem(atPath: original.path),
           let sourceDevice = sourceAttributes[.systemNumber] as? NSNumber,
           let outputDevice = outputAttributes[.systemNumber] as? NSNumber,
           let sourceInode = sourceAttributes[.systemFileNumber] as? NSNumber,
           let outputInode = outputAttributes[.systemFileNumber] as? NSNumber,
           sourceDevice == outputDevice, sourceInode == outputInode {
            throw RenderError.sourceDestinationAlias
        }
    }

    /// Returns a non-existing output URL by appending " 2", " 3", … when needed.
    static func uniqueOutputURL(
        for sourceURL: URL,
        in outputFolder: URL,
        extension ext: String,
        filenameSuffix: String = ""
    ) -> URL {
        let baseName = sourceURL.deletingPathExtension().lastPathComponent + filenameSuffix
        var candidate = outputFolder.appendingPathComponent(baseName).appendingPathExtension(ext)
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = outputFolder
                .appendingPathComponent("\(baseName) \(counter)")
                .appendingPathExtension(ext)
            counter += 1
        }
        return candidate
    }

    /// Legacy helper — returns JPEG output URL for compatibility
    static func outputURL(for sourceURL: URL, in outputFolder: URL) -> URL {
        outputURL(for: sourceURL, in: outputFolder, extension: "jpg")
    }

    // MARK: - Legacy API

    @discardableResult
    @concurrent
    static func renderJPEG(from sourceURL: URL, cameraRaw: CameraRawSettings?, outputFolder: URL,
                           metadataCopier: MetadataCopier? = nil,
                           collisionPolicy: OutputCollisionPolicy = .replaceExisting,
                           reservationOwner: ExportOutputReservationOwner? = nil) async throws -> URL {
        let owner = reservationOwner ?? ExportOutputReservationOwner()
        defer { withExtendedLifetime(owner) {} }
        // JPEG output is always SDR — force SDR render mode so the tone pipeline
        // rolls HDR headroom off into display range instead of clipping it.
        var sdrSettings = cameraRaw
        sdrSettings?.hdrEditMode = 0
        let output = try await loadAndProcessAsync(from: sourceURL, cameraRaw: sdrSettings, outputIsHDR: false)
        let gamut = TargetColorGamut(rawValue: AppDefaults.store.string(forKey: UserDefaultsKeys.exportColorGamutSDR) ?? "") ?? .sRGB
        let colorSpace = gamut.sdrColorSpace
        let quality = AppDefaults.store.object(forKey: UserDefaultsKeys.exportQualitySDR) as? Double ?? 0.92
        let destinationURL = try owner.reserveOutput(for: sourceURL, in: outputFolder,
            extension: "jpg", collisionPolicy: collisionPolicy)
        try writeJPEGWithSourceProperties(
            ciImage: output,
            sourceURL: sourceURL,
            destURL: destinationURL,
            colorSpace: colorSpace,
            quality: quality,
            ctx: CameraRawApproximation.ciContext,
            renderRedacts: sdrSettings?.hasActiveRedaction == true
        )
        if let metadataCopier {
            do {
                try await metadataCopier(sourceURL, destinationURL)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                editedRendererLog.error(
                    "metadataCopier failed for \(sourceURL.lastPathComponent, privacy: .private(mask: .hash)) → \(destinationURL.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)"
                )
                throw error
            }
        }
        return destinationURL
    }

    @discardableResult
    @concurrent
    static func renderHDR(from sourceURL: URL, cameraRaw: CameraRawSettings?, outputFolder: URL,
                          reservationOwner: ExportOutputReservationOwner? = nil) async throws -> URL {
        let owner = reservationOwner ?? ExportOutputReservationOwner()
        defer { withExtendedLifetime(owner) {} }
        // Force HDR render mode so headroom passes through to the HDR encode.
        var hdrSettings = cameraRaw ?? CameraRawSettings()
        hdrSettings.hdrEditMode = 1
        let output = try await loadAndProcessAsync(from: sourceURL, cameraRaw: hdrSettings, outputIsHDR: true)
        return try await renderHDRFormat(output, sourceURL: sourceURL, outputFolder: outputFolder,
                                         reservationOwner: owner)
    }

    /// Converts a RAW source to an unedited Rec. 2020 PQ HDR, 16-bit-per-channel JPEG XL.
    /// Only the selected RAW decode profile is applied; current develop settings and the
    /// general SDR/HDR gamut settings do not affect the archive.
    @discardableResult
    @concurrent
    static func convertRAWTo16BitJXL(
        from sourceURL: URL,
        decodeProfile: RAWDecodeProfile,
        destinationFolder: URL,
        metadataCopier: MetadataCopier? = nil,
        reservationOwner: ExportOutputReservationOwner? = nil
    ) async throws -> URL {
        let owner = reservationOwner ?? ExportOutputReservationOwner()
        defer { withExtendedLifetime(owner) {} }
        guard SupportedImageFormats.isRaw(url: sourceURL) else {
            throw RenderError.rawSourceRequired
        }

        // Always bypass the SDR output tone map so the RAW decoder's scene-referred
        // highlight headroom reaches the Rec. 2020 PQ encode.
        var archiveSettings = CameraRawSettings()
        archiveSettings.hdrEditMode = 1
        let output = try await loadAndProcessAsync(
            from: sourceURL,
            cameraRaw: archiveSettings,
            rawDecodeProfile: decodeProfile,
            outputIsHDR: true,
            orientationPolicy: .rawArchive
        )
        let quality = AppDefaults.store.object(
            forKey: UserDefaultsKeys.exportQualityHDR
        ) as? Double ?? 0.92
        let destinationURL = try reserveRAWArchiveOutput(
            for: sourceURL,
            in: destinationFolder,
            extension: "jxl", owner: owner
        )

        try await encode16BitJXL(
            output,
            to: destinationURL,
            quality: quality,
            colorSpace: rawArchiveConversionColorSpace
        )

        if let metadataCopier {
            do {
                try await metadataCopier(sourceURL, destinationURL)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                editedRendererLog.error(
                    "metadataCopier failed for \(sourceURL.lastPathComponent, privacy: .private(mask: .hash)) → \(destinationURL.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)"
                )
                throw error
            }
        }
        return destinationURL
    }

    /// Converts a RAW source to a losslessly compressed, unedited 16-bit Rec. 2020 PQ
    /// TIFF. Only the requested RAW decode profile is applied.
    @discardableResult
    @concurrent
    static func convertRAWTo16BitTIFF(
        from sourceURL: URL,
        decodeProfile: RAWDecodeProfile,
        destinationFolder: URL,
        metadataCopier: MetadataCopier? = nil,
        reservationOwner: ExportOutputReservationOwner? = nil
    ) async throws -> URL {
        let owner = reservationOwner ?? ExportOutputReservationOwner()
        defer { withExtendedLifetime(owner) {} }
        guard SupportedImageFormats.isRaw(url: sourceURL) else {
            throw RenderError.rawSourceRequired
        }

        var archiveSettings = CameraRawSettings()
        archiveSettings.hdrEditMode = 1
        let output = try await loadAndProcessAsync(
            from: sourceURL,
            cameraRaw: archiveSettings,
            rawDecodeProfile: decodeProfile,
            outputIsHDR: true,
            orientationPolicy: .rawArchive
        )
        let destinationURL = try reserveRAWArchiveOutput(
            for: sourceURL,
            in: destinationFolder,
            extension: "tiff", owner: owner
        )
        let context = CameraRawApproximation.ciContext
        guard let cgImage = context.createCGImage(
            output,
            from: output.extent,
            format: .RGBA16,
            colorSpace: rawArchiveConversionColorSpace
        ) else {
            throw RenderError.encodeFailed
        }
        try writeTIFF(cgImage: cgImage, to: destinationURL, compression: .lzw)

        if let metadataCopier {
            do {
                try await metadataCopier(sourceURL, destinationURL)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                editedRendererLog.error(
                    "metadataCopier failed for \(sourceURL.lastPathComponent, privacy: .private(mask: .hash)) → \(destinationURL.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)"
                )
                throw error
            }
        }
        return destinationURL
    }

    private static func reserveRAWArchiveOutput(for sourceURL: URL, in folder: URL,
                                               extension ext: String, owner: ExportOutputReservationOwner) throws -> URL {
        let candidate = RAWArchiveService.uniqueDestinationURL(for: sourceURL, in: folder, extension: ext)
        let originalBase = sourceURL.deletingPathExtension().lastPathComponent
        let candidateBase = candidate.deletingPathExtension().lastPathComponent
        let suffix = String(candidateBase.dropFirst(originalBase.count))
        let reserved = try owner.reserveOutput(for: sourceURL, in: folder, extension: ext,
            filenameSuffix: suffix, collisionPolicy: .appendNumber)
        // An archive sidecar must not adopt a foreign packet that arrived during naming.
        guard !FileManager.default.fileExists(atPath: XMPSidecarService().sidecarURL(for: reserved).path) else {
            throw RenderError.destinationBusy
        }
        return reserved
    }

    enum SaveAsFormat {
        case jpeg
        case png

        var fileExtension: String {
            switch self {
            case .jpeg: return "jpg"
            case .png: return "png"
            }
        }

        /// The matching export format, used to name the `Edited_<format>` sub-folder.
        var exportFormat: ExportFormatSDR {
            switch self {
            case .jpeg: return .jpeg
            case .png: return .png
            }
        }
    }

    /// Render and save next to the original file in a specific format (JPEG or PNG).
    /// Returns the output URL. Handles name collisions by appending a number.
    @discardableResult
    @concurrent
    static func saveAs(from sourceURL: URL, cameraRaw: CameraRawSettings?, format: SaveAsFormat,
                       destinationFolder: URL? = nil, metadataCopier: MetadataCopier? = nil,
                       reservationOwner: ExportOutputReservationOwner? = nil) async throws -> URL {
        let owner = reservationOwner ?? ExportOutputReservationOwner()
        defer { withExtendedLifetime(owner) {} }
        // Save As always renders SDR (JPEG/PNG) — force SDR render mode so HDR-edited
        // images tonemap into display range instead of clipping.
        var sdrSettings = cameraRaw
        sdrSettings?.hdrEditMode = 0
        let output = try await loadAndProcessAsync(from: sourceURL, cameraRaw: sdrSettings, outputIsHDR: false)
        let gamut = TargetColorGamut(rawValue: AppDefaults.store.string(forKey: UserDefaultsKeys.exportColorGamutSDR) ?? "") ?? .sRGB
        let colorSpace = gamut.sdrColorSpace
        let ctx = CameraRawApproximation.ciContext

        let parentFolder = destinationFolder ?? sourceURL.deletingLastPathComponent()
        let destURL = try owner.reserveOutput(for: sourceURL, in: parentFolder,
            extension: format.fileExtension, collisionPolicy: .appendNumber)

        switch format {
        case .jpeg:
            let quality = AppDefaults.store.object(forKey: UserDefaultsKeys.exportQualitySDR) as? Double ?? 0.92
            try writeJPEGWithSourceProperties(
                ciImage: output,
                sourceURL: sourceURL,
                destURL: destURL,
                colorSpace: colorSpace,
                quality: quality,
                ctx: ctx,
                renderRedacts: cameraRaw?.hasActiveRedaction == true
            )

        case .png:
            guard let data = ctx.pngRepresentation(of: output, format: .RGBA8, colorSpace: colorSpace, options: [:]) else {
                throw RenderError.encodeFailed
            }
            try data.write(to: destURL, options: .atomic)
        }

        if let metadataCopier {
            do {
                try await metadataCopier(sourceURL, destURL)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                editedRendererLog.error(
                    "metadataCopier failed for \(sourceURL.lastPathComponent, privacy: .private(mask: .hash)) → \(destURL.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)"
                )
                throw error
            }
        }
        return destURL
    }

    enum RenderError: LocalizedError {
        case unreadableImage
        case encodeFailed
        case rawSourceRequired
        case sourceDestinationAlias
        case destinationBusy

        var errorDescription: String? {
            switch self {
            case .unreadableImage:
                return "This photo couldn't be opened. It may be damaged, or its camera may not be supported by macOS yet."
            case .encodeFailed:
                return "The exported file couldn't be created. Try another format or check disk space."
            case .rawSourceRequired:
                return "The 16-bit JPEG XL conversion requires a RAW source image."
            case .sourceDestinationAlias:
                return "The export destination refers to the source image. Choose a different destination or filename."
            case .destinationBusy:
                return "Another export is still writing this destination. Try again when it finishes."
            }
        }
    }
}
