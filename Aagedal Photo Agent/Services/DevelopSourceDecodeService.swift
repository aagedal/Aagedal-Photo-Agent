import AppKit
import CoreImage
import Foundation

/// Owns concrete source-decode execution for the Develop workspace.
///
/// The view chooses when a source session starts and the preview-session coordinator decides
/// whether completed pixels are still current. This actor owns how those pixels are produced:
/// RAW quick/final/zoom/precache requests share one serialized executor, non-RAW requests retain
/// their HDR-first fallback order, and every result is corrected into the in-memory orientation
/// before it crosses back to the main actor.
actor DevelopSourceDecodeService {
    struct Source: @unchecked Sendable {
        let image: NSImage?
        let ciImage: CIImage?
    }

    typealias RAWDecoder = @Sendable (
        _ url: URL,
        _ draftMode: Bool,
        _ maxPixelSize: CGFloat?
    ) -> FullScreenImageCache.RAWDecodeResult?

    typealias ProfiledRAWDecoder = @Sendable (
        _ url: URL,
        _ draftMode: Bool,
        _ maxPixelSize: CGFloat?,
        _ decodeProfile: RAWDecodeProfile?
    ) -> FullScreenImageCache.RAWDecodeResult?

    typealias OrientationReader = @Sendable (_ url: URL) -> Int

    static let shared = DevelopSourceDecodeService()

    nonisolated let renderQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        renderQueue.asUnownedSerialExecutor()
    }

    private let rawDecoder: ProfiledRAWDecoder
    private let orientationReader: OrientationReader

    init(
        profiledRAWDecoder: @escaping ProfiledRAWDecoder = { url, draftMode, maxPixelSize, decodeProfile in
            FullScreenImageCache.loadRAWImage(
                from: url,
                draftMode: draftMode,
                maxPixelSize: maxPixelSize,
                decodeProfile: decodeProfile
            )
        },
        orientationReader: @escaping OrientationReader = {
            FullScreenImageCache.fileEXIFOrientation(at: $0)
        },
        renderQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.develop-source-decode", qos: .userInitiated
        )
    ) {
        self.renderQueue = renderQueue
        self.rawDecoder = profiledRAWDecoder
        self.orientationReader = orientationReader
    }

    init(
        rawDecoder: @escaping RAWDecoder,
        orientationReader: @escaping OrientationReader = {
            FullScreenImageCache.fileEXIFOrientation(at: $0)
        },
        renderQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.develop-source-decode", qos: .userInitiated
        )
    ) {
        self.init(
            profiledRAWDecoder: { url, draftMode, maxPixelSize, _ in
                rawDecoder(url, draftMode, maxPixelSize)
            },
            orientationReader: orientationReader,
            renderQueue: renderQueue
        )
    }

    /// Embedded RAW preview extraction uses ImageIO on its own dedicated decode executor, so
    /// keeping it `nonisolated` prevents foreground Phase 1 previews from head-of-line blocking
    /// behind slow background `CIRAWFilter` precaching on `renderQueue`.
    nonisolated func loadEmbeddedRAWPreview(
        from url: URL,
        targetOrientation: Int
    ) async -> Source? {
        guard !Task.isCancelled,
              let result = await FullScreenImageCache.extractEmbeddedPreviewOffPoolWithOrientation(
                  from: url
              ),
              !Task.isCancelled else { return nil }
        let nsImage = NSImage(
            cgImage: result.image,
            size: NSSize(width: result.image.width, height: result.image.height)
        )
        let oriented = Self.orientedToTarget(
            ciImage: CIImage(cgImage: result.image),
            nsImage: nsImage,
            from: result.orientation,
            to: targetOrientation
        )
        return Source(image: oriented.nsImage, ciImage: oriented.ciImage)
    }

    /// Produces the draft RAW pixels used by passive, screen-resolution consumers such as
    /// Clean Feed. The caller owns the adjacent file-orientation snapshot because it must apply
    /// crop coordinates before rotating into the in-memory display orientation. Keeping the
    /// demosaic on this actor prevents passive output from racing Develop's foreground, zoom,
    /// or adjacent-image RAW requests on separate CIRAWFilter executors.
    func loadRAWPreviewSource(
        from url: URL,
        maxPixelSize: CGFloat,
        decodeProfile: RAWDecodeProfile? = nil
    ) -> FullScreenImageCache.RAWDecodeResult? {
        guard !Task.isCancelled,
              let result = rawDecoder(url, true, maxPixelSize, decodeProfile),
              !Task.isCancelled else { return nil }
        return FullScreenImageCache.RAWDecodeResult(
            image: FullScreenImageCache.downsample(result.image, maxPixelSize: maxPixelSize),
            neutralTemperature: result.neutralTemperature,
            neutralTint: result.neutralTint
        )
    }

    /// Serial actor isolation is intentional here. CIRAWFilter can retain hundreds of MiB while
    /// demosaicing, so the foreground decode, zoom upgrade, and adjacent-image pre-cache must not
    /// establish independent transient memory peaks.
    func loadRAW(
        from url: URL,
        maxPixelSize: CGFloat?,
        targetOrientation: Int,
        decodeProfile: RAWDecodeProfile? = nil
    ) -> FullScreenImageCache.RAWDecodeResult? {
        guard !Task.isCancelled else { return nil }
        let fileOrientation = orientationReader(url)
        guard !Task.isCancelled, let result = rawDecoder(url, false, maxPixelSize, decodeProfile),
              !Task.isCancelled else { return nil }
        let oriented = Self.orientedToTarget(
            ciImage: result.image,
            nsImage: nil,
            from: fileOrientation,
            to: targetOrientation
        ).ciImage ?? result.image
        return FullScreenImageCache.RAWDecodeResult(
            image: oriented,
            neutralTemperature: result.neutralTemperature,
            neutralTint: result.neutralTint
        )
    }

    /// Non-RAW preview decoding runs on ImageIO/Core Image off-pool executors; keeping it
    /// `nonisolated` avoids queueing behind background RAW precache work on `renderQueue`.
    /// For the HDR-preserving `CIImage` path, return the oriented `CIImage` directly without
    /// materializing an intermediate `CGImage` + `CIAreaMaximum` headroom probe (which previously
    /// decoded the file twice before `MetalEditPipeline.uploadSourceImage` decoded it a third time).
    nonisolated func loadNonRAWPreview(
        from url: URL,
        maxPixelSize: CGFloat,
        targetOrientation: Int
    ) async -> Source? {
        guard !Task.isCancelled else { return nil }

        if let result = await FullScreenImageCache.loadHDRPreviewOffPoolWithOrientation(
            from: url,
            maxPixelSize: maxPixelSize
        ), !Task.isCancelled {
            let correction = ImageFile.orientationCorrection(
                from: result.orientation,
                to: targetOrientation
            )
            let ciImage = correction == .up ? result.image : result.image.oriented(correction)
            if ciImage.extent.width > 0, ciImage.extent.height > 0 {
                return Source(image: nil, ciImage: ciImage)
            }
        }

        if let result = await FullScreenImageCache.loadDownsampledOffPoolWithOrientation(
            from: url,
            maxPixelSize: maxPixelSize
        ), !Task.isCancelled {
            let image = NSImage(
                cgImage: result.image,
                size: NSSize(width: result.image.width, height: result.image.height)
            )
            let oriented = Self.orientedToTarget(
                ciImage: CIImage(cgImage: result.image),
                nsImage: image,
                from: result.orientation,
                to: targetOrientation
            )
            return Source(image: oriented.nsImage, ciImage: oriented.ciImage)
        }

        guard !Task.isCancelled, let image = NSImage(contentsOf: url) else { return nil }
        let ciImage = image.tiffRepresentation.flatMap { CIImage(data: $0) }
        let fileOrientation = await orientationReader(url)
        let oriented = Self.orientedToTarget(
            ciImage: ciImage,
            nsImage: nil,
            from: fileOrientation,
            to: targetOrientation
        )
        return Source(image: image, ciImage: oriented.ciImage)
    }

    nonisolated func loadNonRAWFullResolution(
        from url: URL,
        targetOrientation: Int
    ) async -> CIImage? {
        guard !Task.isCancelled else { return nil }
        let decoded: (image: CIImage, orientation: Int)?
        if let result = await FullScreenImageCache.loadHDRFullResolutionOffPoolWithOrientation(
            from: url
        ) {
            decoded = result
        } else if let result = await FullScreenImageCache.loadFullResolutionOffPoolWithOrientation(
            from: url
        ) {
            decoded = (CIImage(cgImage: result.image), result.orientation)
        } else {
            decoded = nil
        }
        guard let decoded, !Task.isCancelled else { return nil }
        return Self.orientedToTarget(
            ciImage: decoded.image,
            nsImage: nil,
            from: decoded.orientation,
            to: targetOrientation
        ).ciImage
    }

    /// Decodes an adjacent RAW exactly like Develop's foreground screen-resolution decode
    /// (`loadRAW` with the same size and orientation, no extra resampling) and stores the
    /// texture in `pipeline`'s speculative cache tagged with those decode parameters, so a later
    /// `applyCachedTexture` hit is interchangeable with the decode it replaces. Returns whether
    /// a decode result was handed to the pipeline (it may still reject a stale permit).
    @concurrent
    nonisolated func precacheRAWTexture(
        for url: URL,
        targetOrientation: Int,
        maxPixelSize: CGFloat,
        decodeProfile: RAWDecodeProfile? = nil,
        into pipeline: MetalLivePreviewPipeline
    ) async -> Bool {
        // The permit is taken before decoding: a RAW decode-settings change (which invalidates
        // in-flight permits) during this decode must reject the result decoded with the old
        // settings, rather than let it into the cache after the purge.
        guard !Task.isCancelled,
              let permit = pipeline.beginSpeculativePrecache(),
              let result = await loadRAW(
                  from: url,
                  maxPixelSize: maxPixelSize,
                  targetOrientation: targetOrientation,
                  decodeProfile: decodeProfile
              ),
              !Task.isCancelled else { return false }
        pipeline.precacheTexture(
            for: url,
            ciImage: result.image,
            neutralTemperature: result.neutralTemperature,
            neutralTint: result.neutralTint,
            exifOrientation: targetOrientation,
            decodeMaxPixelSize: maxPixelSize,
            rawDecodeProfile: decodeProfile,
            permit: permit
        )
        return true
    }

    nonisolated static func orientedToTarget(
        ciImage: CIImage?,
        nsImage: NSImage?,
        from fileOrientation: Int,
        to targetOrientation: Int
    ) -> (ciImage: CIImage?, nsImage: NSImage?) {
        let correction = ImageFile.orientationCorrection(
            from: fileOrientation,
            to: targetOrientation
        )
        guard correction != .up else { return (ciImage, nsImage) }
        guard let orientedCI = ciImage?.oriented(correction) else { return (ciImage, nsImage) }
        var orientedNS = nsImage
        if nsImage != nil,
           let cgImage = CameraRawApproximation.ciContext.createCGImage(
               orientedCI,
               from: orientedCI.extent,
               format: .RGBAh,
               colorSpace: CameraRawApproximation.workingColorSpace
           ) {
            orientedNS = NSImage(
                cgImage: cgImage,
                size: NSSize(width: cgImage.width, height: cgImage.height)
            )
        }
        return (orientedCI, orientedNS)
    }
}
