import Foundation
import CoreGraphics
import ImageIO

/// Produces a small cropped image of a detected jersey/bib number, so the photographer can verify
/// what the OCR actually read (a "6" vs an "8") instead of trusting the parsed digit. Crops are
/// taken from a downsampled decode of the source image — legible at thumbnail size, cheap to make —
/// and memoised so scrolling the review queue doesn't re-decode.
nonisolated enum NumberCropService {

    /// Result of a wider context crop around a detected jersey number, along with the
    /// detection's exact bounding box mapped into top-left normalized coordinates (`0...1`)
    /// inside the returned crop image.
    struct ContextualCrop: Sendable {
        let image: CGImage
        let highlightRect: CGRect
    }

    /// Crop the number's box (with padding for context) from `imageURL`. `box` is a normalised
    /// Vision rect (origin bottom-left), matching `NumberDetection.boundingBox`. Returns `nil` if
    /// the image can't be decoded — callers fall back to showing the digit.
    static func crop(imageURL: URL, box: CGRect, maxDimension: CGFloat = 1400, paddingFraction: CGFloat = 0.6) -> CGImage? {
        guard let cgImage = thumbnail(imageURL: imageURL, maxDimension: maxDimension) else { return nil }
        return crop(image: cgImage, box: box, paddingFraction: paddingFraction)
    }

    static func crop(image cgImage: CGImage, box: CGRect, paddingFraction: CGFloat = 0.6) -> CGImage? {
        // Pad the box so the crop shows the number in a little context, then clamp to 0...1.
        let padX = box.width * paddingFraction
        let padY = box.height * paddingFraction
        let padded = CGRect(
            x: box.minX - padX,
            y: box.minY - padY,
            width: box.width + 2 * padX,
            height: box.height + 2 * padY
        ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !padded.isNull else { return cgImage }

        let w = CGFloat(cgImage.width)
        let h = CGFloat(cgImage.height)
        // Vision origin is bottom-left; CGImage cropping origin is top-left → flip y.
        let pixelRect = CGRect(
            x: padded.minX * w,
            y: (1 - padded.minY - padded.height) * h,
            width: padded.width * w,
            height: padded.height * h
        ).integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard !pixelRect.isNull, pixelRect.width >= 1, pixelRect.height >= 1 else { return cgImage }
        return cgImage.cropping(to: pixelRect)
    }

    /// Produces a wider contextual crop around a jersey number for the active item in the review
    /// queue — biasing extra headroom upward so the player's jersey name, shoulders/face, and
    /// surroundings (court vs stands) are visible alongside the digits.
    static func contextCrop(image cgImage: CGImage, box: CGRect) -> ContextualCrop? {
        let w = CGFloat(cgImage.width)
        let h = CGFloat(cgImage.height)
        guard w > 0, h > 0 else { return nil }

        // Generous padding around the detected digits, with extra space above (name & face).
        let padLeft = max(box.width * 2.2, 0.11)
        let padRight = max(box.width * 2.2, 0.11)
        let padAbove = max(box.height * 2.8, 0.14)
        let padBelow = max(box.height * 1.4, 0.07)

        // Vision coordinates: y increases upward, so maxY is above the number and minY is below.
        let rawVisionRect = CGRect(
            x: box.minX - padLeft,
            y: box.minY - padBelow,
            width: box.width + padLeft + padRight,
            height: box.height + padBelow + padAbove
        )
        let clampedVision = rawVisionRect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !clampedVision.isNull, clampedVision.width > 0.001, clampedVision.height > 0.001 else {
            return nil
        }

        let pixelRect = CGRect(
            x: clampedVision.minX * w,
            y: (1 - clampedVision.maxY) * h,
            width: clampedVision.width * w,
            height: clampedVision.height * h
        ).integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard !pixelRect.isNull, pixelRect.width >= 1, pixelRect.height >= 1,
              let cropped = cgImage.cropping(to: pixelRect) else {
            return nil
        }

        // Convert the actual pixel-snapped crop rect back to Vision coords so the highlight box
        // aligns to the exact cropped pixels.
        let actualVision = CGRect(
            x: pixelRect.minX / w,
            y: 1 - pixelRect.maxY / h,
            width: pixelRect.width / w,
            height: pixelRect.height / h
        )
        let relX = (box.minX - actualVision.minX) / actualVision.width
        let relTop = (actualVision.maxY - box.maxY) / actualVision.height
        let relW = box.width / actualVision.width
        let relH = box.height / actualVision.height
        let highlight = CGRect(x: relX, y: relTop, width: relW, height: relH)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))

        return ContextualCrop(image: cropped, highlightRect: highlight.isNull ? .zero : highlight)
    }

    /// A downsampled decode of the whole image (EXIF-oriented), for showing a number in context
    /// with its box drawn on top.
    static func thumbnail(imageURL: URL, maxDimension: CGFloat = 520) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// Process-wide memo of number crops, keyed by image path + box. `CGImage` is `Sendable`.
actor NumberCropCache {
    static let shared = NumberCropCache()

    private final class ImageBox: NSObject {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private final class ContextualCropBox: NSObject {
        let crop: NumberCropService.ContextualCrop
        init(_ crop: NumberCropService.ContextualCrop) { self.crop = crop }
    }

    private let crops = NSCache<NSString, ImageBox>()
    private let contextCrops = NSCache<NSString, ContextualCropBox>()
    private let previews = NSCache<NSString, ImageBox>()
    /// Small standalone bitmaps for face-group cards; unlike `crops` they don't retain the decode.
    private let tiles = NSCache<NSString, ImageBox>()
    private let sources = NSCache<NSString, ImageBox>()

    init() {
        // Keep the process-wide review cache useful without allowing an hours-long
        // sports session to retain every decoded photograph it has ever displayed.
        crops.countLimit = 256
        crops.totalCostLimit = 32 * 1024 * 1024
        contextCrops.countLimit = 128
        contextCrops.totalCostLimit = 32 * 1024 * 1024
        previews.countLimit = 64
        previews.totalCostLimit = 32 * 1024 * 1024
        tiles.countLimit = 512
        tiles.totalCostLimit = 48 * 1024 * 1024
        sources.countLimit = 24
        sources.totalCostLimit = 64 * 1024 * 1024
    }

    private func key(url: URL, box: CGRect) -> String {
        "\(fileVersionKey(url))#\(Int(box.minX * 10000)),\(Int(box.minY * 10000)),\(Int(box.width * 10000)),\(Int(box.height * 10000))"
    }

    private func fileVersionKey(_ url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let modified = values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
        return "\(url.standardizedFileURL.path)#\(modified)#\(values?.fileSize ?? -1)"
    }

    private func cost(of image: CGImage) -> Int {
        let (bytes, overflow) = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
        return overflow ? Int.max : bytes
    }

    private func cachedSource(for imageURL: URL) -> CGImage? {
        let sourceKey = fileVersionKey(imageURL) as NSString
        if let hit = sources.object(forKey: sourceKey) {
            return hit.image
        }
        guard let decoded = NumberCropService.thumbnail(imageURL: imageURL, maxDimension: 1400) else { return nil }
        sources.setObject(ImageBox(decoded), forKey: sourceKey, cost: cost(of: decoded))
        return decoded
    }

    /// A face with its surroundings: some hair above, the shoulders and shirt below.
    struct FaceContextCrop: Sendable {
        let image: CGImage
        /// Where the face sits in `image`, normalised with the origin at the top left.
        let faceBox: CGRect
    }

    /// The area around a face (Vision rect, origin bottom left), for comparing hairlines and
    /// clothes when the face crop alone isn't enough.
    func faceContext(imageURL: URL, faceRect: CGRect) -> FaceContextCrop? {
        guard faceRect.width > 0, faceRect.height > 0, let source = cachedSource(for: imageURL) else { return nil }
        let w = faceRect.width, h = faceRect.height
        // Vision's y grows upward: a little above the face, more below it for the shirt.
        let wanted = CGRect(x: faceRect.midX - w * 1.6, y: faceRect.minY - h * 2.4, width: w * 3.2, height: h * 4.2)
        let box = wanted.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !box.isNull, box.width > 0, box.height > 0,
              let image = NumberCropService.crop(image: source, box: box, paddingFraction: 0) else { return nil }
        let faceBox = CGRect(x: (faceRect.minX - box.minX) / box.width,
                             y: (box.maxY - faceRect.maxY) / box.height,
                             width: w / box.width, height: h / box.height)
        return FaceContextCrop(image: image, faceBox: faceBox)
    }

    func crop(imageURL: URL, box: CGRect) -> CGImage? {
        let cropKey = key(url: imageURL, box: box) as NSString
        if let hit = crops.object(forKey: cropKey) { return hit.image }
        guard let source = cachedSource(for: imageURL) else { return nil }
        guard let image = NumberCropService.crop(image: source, box: box) else { return nil }
        // A cropped CGImage may retain its parent's provider, so charge the source
        // decode rather than only the crop's visible byte rectangle.
        crops.setObject(ImageBox(image), forKey: cropKey, cost: cost(of: source))
        return image
    }

    /// Square, card-sized picture of a number. Returns `nil` without decoding when the requesting
    /// card has already scrolled away.
    func tile(imageURL: URL, box: CGRect, side: Int = 180) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let tileKey = "\(key(url: imageURL, box: box))#tile\(side)" as NSString
        if let hit = tiles.object(forKey: tileKey) { return hit.image }
        guard let source = cachedSource(for: imageURL),
              let cropped = NumberCropService.crop(image: source, box: box),
              let context = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        let scale = max(CGFloat(side) / CGFloat(cropped.width), CGFloat(side) / CGFloat(cropped.height))
        let size = CGSize(width: CGFloat(cropped.width) * scale, height: CGFloat(cropped.height) * scale)
        context.interpolationQuality = .high
        context.draw(cropped, in: CGRect(
            x: (CGFloat(side) - size.width) / 2, y: (CGFloat(side) - size.height) / 2,
            width: size.width, height: size.height
        ))
        guard let image = context.makeImage() else { return nil }
        tiles.setObject(ImageBox(image), forKey: tileKey, cost: cost(of: image))
        return image
    }

    /// Wider contextual crop around a detected number for the active review queue card.
    func contextCrop(imageURL: URL, box: CGRect) -> NumberCropService.ContextualCrop? {
        let cropKey = "\(key(url: imageURL, box: box))#ctx" as NSString
        if let hit = contextCrops.object(forKey: cropKey) { return hit.crop }
        guard let source = cachedSource(for: imageURL),
              let result = NumberCropService.contextCrop(image: source, box: box) else { return nil }
        contextCrops.setObject(ContextualCropBox(result), forKey: cropKey, cost: cost(of: source))
        return result
    }

    /// Whole-image preview (downsampled), keyed by path.
    func preview(imageURL: URL) -> CGImage? {
        let k = fileVersionKey(imageURL) as NSString
        if let hit = previews.object(forKey: k) { return hit.image }
        guard let image = NumberCropService.thumbnail(imageURL: imageURL) else { return nil }
        previews.setObject(ImageBox(image), forKey: k, cost: cost(of: image))
        return image
    }

    func removeAll() {
        crops.removeAllObjects()
        contextCrops.removeAllObjects()
        previews.removeAllObjects()
        tiles.removeAllObjects()
        sources.removeAllObjects()
    }
}
