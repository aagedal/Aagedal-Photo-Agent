import CoreGraphics
import CoreImage

/// Pure CoreImage crop/straighten geometry shared by `CameraRawApproximation` and
/// `AutoDevelopDraftService` (including the standalone `Photo Agent MCP` helper target).
nonisolated enum CameraRawCropApplier {
    static func applyCrop(
        to input: CIImage,
        originalExtent: CGRect,
        settings: CameraRawSettings?,
        exifOrientation: Int = 1
    ) -> CIImage {
        guard let sensorCrop = settings?.crop else { return input }
        let crop = sensorCrop.transformedForDisplay(orientation: exifOrientation)
        let hasCrop = crop.hasCrop ?? false
        let angle = crop.angle ?? 0

        let rawTop = crop.top ?? 0, rawLeft = crop.left ?? 0
        let rawBottom = crop.bottom ?? 1, rawRight = crop.right ?? 1
        let regionTop = min(rawTop, rawBottom)
        let regionLeft = min(rawLeft, rawRight)
        let regionBottom = max(rawTop, rawBottom)
        let regionRight = max(rawLeft, rawRight)

        let epsilon = 0.0001
        let hasNonDefaultBounds = abs(regionTop) > epsilon
            || abs(regionLeft) > epsilon
            || abs(regionBottom - 1) > epsilon
            || abs(regionRight - 1) > epsilon
        let hasRotation = abs(angle) > epsilon

        guard hasCrop || hasNonDefaultBounds || hasRotation else { return input }
        guard regionRight > regionLeft, regionBottom > regionTop else { return input }

        let extent = originalExtent
        let x = extent.minX + (regionLeft * extent.width)
        let y = extent.minY + ((1 - regionBottom) * extent.height)
        let width = (regionRight - regionLeft) * extent.width
        let height = (regionBottom - regionTop) * extent.height
        guard width > 1, height > 1 else { return input }
        let fullCropRect = CGRect(x: x, y: y, width: width, height: height)

        guard hasRotation else {
            let cropRect = pixelAlignedCropRect(fullCropRect, within: input.extent)
            guard !cropRect.isNull, cropRect.width >= 1, cropRect.height >= 1 else { return input }
            return input.cropped(to: cropRect)
        }

        let viewRadians = CGFloat(angle * .pi / 180.0)
        let imageCenter = CGPoint(x: extent.midX, y: extent.midY)
        let transform = CGAffineTransform(translationX: imageCenter.x, y: imageCenter.y)
            .rotated(by: viewRadians)
            .translatedBy(x: -imageCenter.x, y: -imageCenter.y)
        let rotatedBounds = input.extent.applying(transform)
        let rotated = input.clampedToExtent().transformed(by: transform)

        let cropCenter = CGPoint(x: fullCropRect.midX, y: fullCropRect.midY)
        let newCenter = cropCenter.applying(transform)

        let rawCropRect = CGRect(
            x: newCenter.x - width / 2,
            y: newCenter.y - height / 2,
            width: width,
            height: height
        )
        let actualCropRect = pixelAlignedCropRect(rawCropRect, within: rotatedBounds)
        guard !actualCropRect.isNull, actualCropRect.width >= 1, actualCropRect.height >= 1 else { return input }

        return rotated.cropped(to: actualCropRect)
    }

    static func pixelAlignedCropRect(_ rect: CGRect, within bounds: CGRect) -> CGRect {
        let intersected = rect.intersection(bounds)
        guard !intersected.isNull, intersected.width > 1, intersected.height > 1 else {
            return .null
        }
        let boundMinX = bounds.minX.rounded(.up)
        let boundMinY = bounds.minY.rounded(.up)
        let boundMaxX = bounds.maxX.rounded(.down)
        let boundMaxY = bounds.maxY.rounded(.down)
        guard boundMaxX > boundMinX, boundMaxY > boundMinY else {
            return .null
        }
        let minX = min(max(intersected.minX.rounded(), boundMinX), boundMaxX - 1)
        let minY = min(max(intersected.minY.rounded(), boundMinY), boundMaxY - 1)
        let maxX = max(minX + 1, min(intersected.maxX.rounded(), boundMaxX))
        let maxY = max(minY + 1, min(intersected.maxY.rounded(), boundMaxY))
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
