import CoreImage
import CoreML
import Foundation

/// Fast 3-channel Color Guided Filter in Oklab space (He & Sun 2015), used to snap coarse neural
/// segmentation masks (SAM 2.1's 256×256 logits, SkySeg's 320×320 map) cleanly onto the
/// photograph's actual luminance and chromatic edges without halos.
///
/// The per-image Oklab guide and inverse covariance matrices depend only on the source photograph
/// and are weakly cached per `CIImage`, so subsequent clicks, refinements, or sky/object masks on
/// the same photo skip Core Image rendering, Oklab conversion, and 9 of the 13 box filters.
nonisolated enum AIMaskGuidedFilter {
    /// Precomputed 8-bit sRGB → linear RGB lookup table so Oklab conversion needs no per-pixel `pow`.
    private static let sRGBToLinearLUT: [Float] = (0..<256).map { index in
        let s = Float(index) / 255.0
        return s <= 0.04045 ? s / 12.92 : powf((s + 0.055) / 1.055, 2.4)
    }

    private struct PreparedGuide: Sendable {
        let width: Int
        let height: Int
        let subWidth: Int
        let subHeight: Int
        let subRadius: Int
        let fullL: [Float]
        let fullA: [Float]
        let fullB: [Float]
        let subL: [Float]
        let subA: [Float]
        let subB: [Float]
        let meanL: [Float]
        let meanA: [Float]
        let meanB: [Float]
        // Symmetric 3×3 inverse of (Σ + εI) at each half-res pixel.
        let inv00: [Float]
        let inv01: [Float]
        let inv02: [Float]
        let inv11: [Float]
        let inv12: [Float]
        let inv22: [Float]
    }

    private final class GuideCache: @unchecked Sendable {
        static let shared = GuideCache()

        private struct Key: Equatable {
            var width: Int
            var height: Int
            var radius: Int
            var epsilonBits: UInt32
        }

        private let lock = NSLock()
        private weak var cachedImage: CIImage?
        private var cachedKey: Key?
        private var cachedGuide: PreparedGuide?
        private var pressureRegistration: ImageMemoryCoordinator.Registration?

        private init(memoryCoordinator: ImageMemoryCoordinator = .shared) {
            pressureRegistration = memoryCoordinator.registerPressureEviction(level: .warning) { [weak self] in
                self?.clear()
            }
        }

        func clear() {
            lock.withLock {
                cachedImage = nil
                cachedKey = nil
                cachedGuide = nil
            }
        }

        func evictIfImageDeallocated() {
            lock.withLock {
                if cachedImage == nil {
                    cachedKey = nil
                    cachedGuide = nil
                }
            }
        }

        func guide(
            for image: CIImage,
            width: Int,
            height: Int,
            radius: Int,
            epsilon: Float
        ) -> PreparedGuide? {
            let key = Key(width: width, height: height, radius: radius, epsilonBits: epsilon.bitPattern)
            if let existing = lock.withLock({ () -> PreparedGuide? in
                guard cachedImage === image, cachedKey == key else { return nil }
                return cachedGuide
            }) {
                return existing
            }

            let extent = image.extent
            guard extent.width > 0, extent.height > 0,
                  extent.width.isFinite, extent.height.isFinite else { return nil }
            let scaled = image
                .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
                .transformed(by: CGAffineTransform(
                    scaleX: CGFloat(width) / extent.width,
                    y: CGFloat(height) / extent.height
                ))
            var rgba = [UInt8](repeating: 0, count: width * height * 4)
            AIMaskImageTensor.sharedContext.render(
                scaled,
                toBitmap: &rgba,
                rowBytes: width * 4,
                bounds: CGRect(x: 0, y: 0, width: width, height: height),
                format: .RGBA8,
                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
            )

            let built = AIMaskGuidedFilter.prepareGuide(
                guideRGBA: rgba,
                width: width,
                height: height,
                radius: radius,
                epsilon: epsilon
            )
            lock.withLock {
                cachedImage = image
                cachedKey = key
                cachedGuide = built
            }
            return built
        }
    }

    static func evictCacheIfImageDeallocated() {
        GuideCache.shared.evictIfImageDeallocated()
    }

    /// Renders (or reuses cached) `guideImage` at `width × height` in top-to-bottom sRGB order and
    /// refines `mask` (`[0, 1]`, top-to-bottom) against its Oklab edges.
    static func refine(
        mask: [Float],
        guideImage: CIImage,
        width: Int,
        height: Int,
        radius: Int,
        epsilon: Float
    ) -> [Float] {
        guard width > 0, height > 0, radius > 0, mask.count == width * height,
              let guide = GuideCache.shared.guide(
                  for: guideImage,
                  width: width,
                  height: height,
                  radius: radius,
                  epsilon: epsilon
              ) else { return mask }
        let sanitized = mask.map { $0.isFinite ? min(max($0, 0), 1) : 0 }
        return apply(mask: sanitized, guide: guide)
    }

    /// Pure 3-channel Oklab color Guided Filter operating on top-to-bottom `RGBA8` guide pixels
    /// and a `[0, 1]` mask buffer of size `width * height`.
    static func refine(
        mask: [Float],
        guideRGBA: [UInt8],
        width: Int,
        height: Int,
        radius: Int,
        epsilon: Float
    ) -> [Float] {
        let count = width * height
        guard width > 0, height > 0, radius > 0,
              mask.count == count, guideRGBA.count == count * 4 else { return mask }
        let guide = prepareGuide(
            guideRGBA: guideRGBA,
            width: width,
            height: height,
            radius: radius,
            epsilon: epsilon
        )
        let sanitized = mask.map { $0.isFinite ? min(max($0, 0), 1) : 0 }
        return apply(mask: sanitized, guide: guide)
    }

    private static func prepareGuide(
        guideRGBA: [UInt8],
        width: Int,
        height: Int,
        radius: Int,
        epsilon: Float
    ) -> PreparedGuide {
        let count = width * height
        var fullL = [Float](repeating: 0, count: count)
        var fullA = [Float](repeating: 0, count: count)
        var fullB = [Float](repeating: 0, count: count)

        let lut = sRGBToLinearLUT
        for i in 0..<count {
            let base = i * 4
            let r = lut[Int(guideRGBA[base])]
            let g = lut[Int(guideRGBA[base + 1])]
            let b = lut[Int(guideRGBA[base + 2])]

            let lmsL = cbrtf(max(0, 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b))
            let lmsM = cbrtf(max(0, 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b))
            let lmsS = cbrtf(max(0, 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b))

            fullL[i] = 0.2104542553 * lmsL + 0.7936177850 * lmsM - 0.0040720468 * lmsS
            fullA[i] = 1.9779984951 * lmsL - 2.4285922050 * lmsM + 0.4505937099 * lmsS
            fullB[i] = 0.0259040371 * lmsL + 0.7827717662 * lmsM - 0.8086757660 * lmsS
        }

        // Fast Guided Filter (He & Sun 2015): compute linear coefficients at half resolution for
        // full-size masks (> 128 px) and upsample coefficients to full-res Oklab channels (~4× faster).
        let useSubsample = max(width, height) > 128 && radius >= 2
        let subWidth = useSubsample ? max(1, (width + 1) / 2) : width
        let subHeight = useSubsample ? max(1, (height + 1) / 2) : height
        let subRadius = useSubsample ? max(1, radius / 2) : radius
        let subCount = subWidth * subHeight

        let subL = useSubsample ? downsample2x(fullL, width: width, height: height, outWidth: subWidth, outHeight: subHeight) : fullL
        let subA = useSubsample ? downsample2x(fullA, width: width, height: height, outWidth: subWidth, outHeight: subHeight) : fullA
        let subB = useSubsample ? downsample2x(fullB, width: width, height: height, outWidth: subWidth, outHeight: subHeight) : fullB

        var scratch = [Float](repeating: 0, count: subCount)
        var temp = [Float](repeating: 0, count: subCount)

        func box(_ input: [Float]) -> [Float] {
            boxFilter(input, width: subWidth, height: subHeight, radius: subRadius, scratch: &scratch)
        }
        func productBox(_ u: [Float], _ v: [Float]) -> [Float] {
            for i in 0..<subCount { temp[i] = u[i] * v[i] }
            return boxFilter(temp, width: subWidth, height: subHeight, radius: subRadius, scratch: &scratch)
        }

        let meanL = box(subL)
        let meanA = box(subA)
        let meanB = box(subB)

        let corrLL = productBox(subL, subL)
        let corrLA = productBox(subL, subA)
        let corrLB = productBox(subL, subB)
        let corrAA = productBox(subA, subA)
        let corrAB = productBox(subA, subB)
        let corrBB = productBox(subB, subB)

        var inv00 = [Float](repeating: 0, count: subCount)
        var inv01 = [Float](repeating: 0, count: subCount)
        var inv02 = [Float](repeating: 0, count: subCount)
        var inv11 = [Float](repeating: 0, count: subCount)
        var inv12 = [Float](repeating: 0, count: subCount)
        var inv22 = [Float](repeating: 0, count: subCount)

        let eps = Double(max(epsilon, 1e-7))
        for i in 0..<subCount {
            let mL = Double(meanL[i])
            let mA = Double(meanA[i])
            let mB = Double(meanB[i])

            let vLL = Double(corrLL[i]) - mL * mL + eps
            let vLA = Double(corrLA[i]) - mL * mA
            let vLB = Double(corrLB[i]) - mL * mB
            let vAA = Double(corrAA[i]) - mA * mA + eps
            let vAB = Double(corrAB[i]) - mA * mB
            let vBB = Double(corrBB[i]) - mB * mB + eps

            let c00 = vAA * vBB - vAB * vAB
            let c01 = -(vLA * vBB - vAB * vLB)
            let c02 = vLA * vAB - vAA * vLB
            let c11 = vLL * vBB - vLB * vLB
            let c12 = -(vLL * vAB - vLA * vLB)
            let c22 = vLL * vAA - vLA * vLA

            let det = vLL * c00 + vLA * c01 + vLB * c02
            if det > 1e-18 {
                let invDet = 1.0 / det
                inv00[i] = Float(c00 * invDet)
                inv01[i] = Float(c01 * invDet)
                inv02[i] = Float(c02 * invDet)
                inv11[i] = Float(c11 * invDet)
                inv12[i] = Float(c12 * invDet)
                inv22[i] = Float(c22 * invDet)
            }
        }

        return PreparedGuide(
            width: width,
            height: height,
            subWidth: subWidth,
            subHeight: subHeight,
            subRadius: subRadius,
            fullL: fullL,
            fullA: fullA,
            fullB: fullB,
            subL: subL,
            subA: subA,
            subB: subB,
            meanL: meanL,
            meanA: meanA,
            meanB: meanB,
            inv00: inv00,
            inv01: inv01,
            inv02: inv02,
            inv11: inv11,
            inv12: inv12,
            inv22: inv22
        )
    }

    private static func apply(mask: [Float], guide: PreparedGuide) -> [Float] {
        let useSubsample = guide.subWidth != guide.width || guide.subHeight != guide.height
        let subCount = guide.subWidth * guide.subHeight
        let subP = useSubsample
            ? downsample2x(mask, width: guide.width, height: guide.height, outWidth: guide.subWidth, outHeight: guide.subHeight)
            : mask

        var scratch = [Float](repeating: 0, count: subCount)
        var temp = [Float](repeating: 0, count: subCount)

        func box(_ input: [Float]) -> [Float] {
            boxFilter(input, width: guide.subWidth, height: guide.subHeight, radius: guide.subRadius, scratch: &scratch)
        }
        func productBox(_ u: [Float], _ v: [Float]) -> [Float] {
            for i in 0..<subCount { temp[i] = u[i] * v[i] }
            return boxFilter(temp, width: guide.subWidth, height: guide.subHeight, radius: guide.subRadius, scratch: &scratch)
        }

        let meanP = box(subP)
        let corrLP = productBox(guide.subL, subP)
        let corrAP = productBox(guide.subA, subP)
        let corrBP = productBox(guide.subB, subP)

        var coeffL = [Float](repeating: 0, count: subCount)
        var coeffA = [Float](repeating: 0, count: subCount)
        var coeffB = [Float](repeating: 0, count: subCount)
        var bias = [Float](repeating: 0, count: subCount)

        for i in 0..<subCount {
            let mP = meanP[i]
            let covLP = corrLP[i] - guide.meanL[i] * mP
            let covAP = corrAP[i] - guide.meanA[i] * mP
            let covBP = corrBP[i] - guide.meanB[i] * mP

            let aL = guide.inv00[i] * covLP + guide.inv01[i] * covAP + guide.inv02[i] * covBP
            let aA = guide.inv01[i] * covLP + guide.inv11[i] * covAP + guide.inv12[i] * covBP
            let aB = guide.inv02[i] * covLP + guide.inv12[i] * covAP + guide.inv22[i] * covBP

            coeffL[i] = aL
            coeffA[i] = aA
            coeffB[i] = aB
            bias[i] = mP - (aL * guide.meanL[i] + aA * guide.meanA[i] + aB * guide.meanB[i])
        }

        let meanCoeffL = box(coeffL)
        let meanCoeffA = box(coeffA)
        let meanCoeffB = box(coeffB)
        let meanBias = box(bias)

        let fullCount = guide.width * guide.height
        var output = [Float](repeating: 0, count: fullCount)
        if !useSubsample {
            for i in 0..<fullCount {
                let value = meanCoeffL[i] * guide.fullL[i]
                    + meanCoeffA[i] * guide.fullA[i]
                    + meanCoeffB[i] * guide.fullB[i]
                    + meanBias[i]
                output[i] = value.isFinite ? min(max(value, 0), 1) : 0
            }
            return output
        }

        let upL = upsampleBilinear(meanCoeffL, inWidth: guide.subWidth, inHeight: guide.subHeight, outWidth: guide.width, outHeight: guide.height)
        let upA = upsampleBilinear(meanCoeffA, inWidth: guide.subWidth, inHeight: guide.subHeight, outWidth: guide.width, outHeight: guide.height)
        let upB = upsampleBilinear(meanCoeffB, inWidth: guide.subWidth, inHeight: guide.subHeight, outWidth: guide.width, outHeight: guide.height)
        let upBias = upsampleBilinear(meanBias, inWidth: guide.subWidth, inHeight: guide.subHeight, outWidth: guide.width, outHeight: guide.height)

        for i in 0..<fullCount {
            let value = upL[i] * guide.fullL[i]
                + upA[i] * guide.fullA[i]
                + upB[i] * guide.fullB[i]
                + upBias[i]
            output[i] = value.isFinite ? min(max(value, 0), 1) : 0
        }
        return output
    }

    private static func downsample2x(
        _ input: [Float],
        width: Int,
        height: Int,
        outWidth: Int,
        outHeight: Int
    ) -> [Float] {
        var result = [Float](repeating: 0, count: outWidth * outHeight)
        for y in 0..<outHeight {
            let y0 = min(y * 2, height - 1)
            let y1 = min(y0 + 1, height - 1)
            let row0 = y0 * width
            let row1 = y1 * width
            let dstRow = y * outWidth
            for x in 0..<outWidth {
                let x0 = min(x * 2, width - 1)
                let x1 = min(x0 + 1, width - 1)
                result[dstRow + x] = 0.25 * (
                    input[row0 + x0] + input[row0 + x1] + input[row1 + x0] + input[row1 + x1]
                )
            }
        }
        return result
    }

    private static func upsampleBilinear(
        _ input: [Float],
        inWidth: Int,
        inHeight: Int,
        outWidth: Int,
        outHeight: Int
    ) -> [Float] {
        func taps(_ inCount: Int, _ outCount: Int) -> [(Int, Int, Float)] {
            (0..<outCount).map { index in
                let source = (Float(index) + 0.5) * Float(inCount) / Float(outCount) - 0.5
                let clamped = min(max(source, 0), Float(inCount - 1))
                let lower = Int(clamped.rounded(.down))
                let upper = min(lower + 1, inCount - 1)
                return (lower, upper, clamped - Float(lower))
            }
        }
        let cols = taps(inWidth, outWidth)
        let rows = taps(inHeight, outHeight)
        var result = [Float](repeating: 0, count: outWidth * outHeight)
        for y in 0..<outHeight {
            let (top, bottom, fy) = rows[y]
            let topRow = top * inWidth
            let bottomRow = bottom * inWidth
            let dstRow = y * outWidth
            for x in 0..<outWidth {
                let (left, right, fx) = cols[x]
                let u = input[topRow + left] * (1 - fx) + input[topRow + right] * fx
                let l = input[bottomRow + left] * (1 - fx) + input[bottomRow + right] * fx
                result[dstRow + x] = u * (1 - fy) + l * fy
            }
        }
        return result
    }

    /// Exact O(N) separable box filter with valid-window border normalization.
    private static func boxFilter(
        _ input: [Float],
        width: Int,
        height: Int,
        radius: Int,
        scratch: inout [Float]
    ) -> [Float] {
        var prefix = [Double](repeating: 0, count: max(width, height) + 1)

        // Horizontal pass into `scratch`.
        for y in 0..<height {
            let rowStart = y * width
            prefix[0] = 0
            for x in 0..<width {
                prefix[x + 1] = prefix[x] + Double(input[rowStart + x])
            }
            for x in 0..<width {
                let lo = max(0, x - radius)
                let hi = min(width - 1, x + radius)
                scratch[rowStart + x] = Float((prefix[hi + 1] - prefix[lo]) / Double(hi - lo + 1))
            }
        }

        // Vertical pass into `output`.
        var output = [Float](repeating: 0, count: width * height)
        for x in 0..<width {
            prefix[0] = 0
            for y in 0..<height {
                prefix[y + 1] = prefix[y] + Double(scratch[y * width + x])
            }
            for y in 0..<height {
                let lo = max(0, y - radius)
                let hi = min(height - 1, y + radius)
                output[y * width + x] = Float((prefix[hi + 1] - prefix[lo]) / Double(hi - lo + 1))
            }
        }
        return output
    }
}

/// Shared Core ML image tensor preparation (ImageNet-normalized RGB NCHW) for BiRefNet and SkySeg.
nonisolated enum AIMaskImageTensor {
    /// Shared thread-safe `CIContext` so AI mask segmenters and Guided Filter reuse one GPU pipeline.
    static let sharedContext = CIContext(options: [.cacheIntermediates: false])

    static func renderImageNetNormalizedNCHW(
        from image: CIImage,
        side: Int,
        context: CIContext = sharedContext
    ) throws -> MLMultiArray {
        let extent = image.extent
        guard side > 0, extent.width > 0, extent.height > 0,
              extent.width.isFinite, extent.height.isFinite else {
            throw AIMaskGeneratorError.couldNotGenerateMask
        }

        let target = CGFloat(side)
        let scaled = image
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: target / extent.width, y: target / extent.height))

        let pixelCount = side * side
        var rgba = [UInt8](repeating: 0, count: pixelCount * 4)
        context.render(
            scaled,
            toBitmap: &rgba,
            rowBytes: side * 4,
            bounds: CGRect(x: 0, y: 0, width: target, height: target),
            format: .RGBA8,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
        )

        let tensor = try MLMultiArray(
            shape: [1, 3, NSNumber(value: side), NSNumber(value: side)],
            dataType: .float32
        )
        let ptr = tensor.dataPointer.bindMemory(to: Float.self, capacity: 3 * pixelCount)
        let inv255: Float = 1.0 / 255.0
        let meanR: Float = 0.485, invStdR: Float = 1.0 / 0.229
        let meanG: Float = 0.456, invStdG: Float = 1.0 / 0.224
        let meanB: Float = 0.406, invStdB: Float = 1.0 / 0.225

        let gOffset = pixelCount
        let bOffset = pixelCount * 2
        for i in 0..<pixelCount {
            let base = i * 4
            ptr[i] = (Float(rgba[base]) * inv255 - meanR) * invStdR
            ptr[gOffset + i] = (Float(rgba[base + 1]) * inv255 - meanG) * invStdG
            ptr[bOffset + i] = (Float(rgba[base + 2]) * inv255 - meanB) * invStdB
        }
        return tensor
    }

    /// Bilinearly resamples a top-to-bottom square `[0, 1]` probability plane onto `width × height`
    /// with `align_corners=False` pixel-center alignment.
    static func resampleBilinear(
        plane: [Float],
        side: Int,
        width: Int,
        height: Int
    ) -> [Float] {
        guard side > 0, plane.count >= side * side, width > 0, height > 0 else { return [] }

        func taps(_ count: Int) -> [(Int, Int, Float)] {
            (0..<count).map { index in
                let source = (Float(index) + 0.5) * Float(side) / Float(count) - 0.5
                let clamped = min(max(source, 0), Float(side - 1))
                let lower = Int(clamped.rounded(.down))
                let upper = min(lower + 1, side - 1)
                return (lower, upper, clamped - Float(lower))
            }
        }
        let columns = taps(width)
        let rows = taps(height)

        var result = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            let (top, bottom, fy) = rows[y]
            let topRow = top * side
            let bottomRow = bottom * side
            for x in 0..<width {
                let (left, right, fx) = columns[x]
                let upper = plane[topRow + left] * (1 - fx) + plane[topRow + right] * fx
                let lower = plane[bottomRow + left] * (1 - fx) + plane[bottomRow + right] * fx
                result[y * width + x] = min(max(upper * (1 - fy) + lower * fy, 0), 1)
            }
        }
        return result
    }
}
