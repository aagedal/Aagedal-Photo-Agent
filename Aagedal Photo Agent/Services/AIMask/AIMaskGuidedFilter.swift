import CoreImage
import CoreML
import Foundation

/// Color Guided Filter in Oklab space (He et al. 2013), used to snap coarse neural segmentation
/// masks (SAM 2.1's 256×256 logits, SkySeg's 320×320 map) cleanly onto the photograph's actual
/// luminance and chromatic edges (hair, foliage, rooflines) without halos.
nonisolated enum AIMaskGuidedFilter {
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    /// Precomputed 8-bit sRGB → linear RGB lookup table so Oklab conversion needs no per-pixel `pow`.
    private static let sRGBToLinearLUT: [Float] = (0..<256).map { index in
        let s = Float(index) / 255.0
        return s <= 0.04045 ? s / 12.92 : powf((s + 0.055) / 1.055, 2.4)
    }

    /// Renders `guideImage` at `width × height` in top-to-bottom sRGB RGBA8 order and refines
    /// `mask` (values in `[0, 1]`, top-to-bottom) against its Oklab edges.
    static func refine(
        mask: [Float],
        guideImage: CIImage,
        width: Int,
        height: Int,
        radius: Int,
        epsilon: Float
    ) -> [Float] {
        guard width > 0, height > 0, mask.count == width * height else { return mask }
        let extent = guideImage.extent
        guard extent.width > 0, extent.height > 0, extent.width.isFinite, extent.height.isFinite else {
            return mask
        }
        let scaled = guideImage
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(
                scaleX: CGFloat(width) / extent.width,
                y: CGFloat(height) / extent.height
            ))
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        ciContext.render(
            scaled,
            toBitmap: &rgba,
            rowBytes: width * 4,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            format: .RGBA8,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
        )
        return refine(
            mask: mask,
            guideRGBA: rgba,
            width: width,
            height: height,
            radius: radius,
            epsilon: epsilon
        )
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

        var lChannel = [Float](repeating: 0, count: count)
        var aChannel = [Float](repeating: 0, count: count)
        var bChannel = [Float](repeating: 0, count: count)

        let lut = sRGBToLinearLUT
        for i in 0..<count {
            let base = i * 4
            let r = lut[Int(guideRGBA[base])]
            let g = lut[Int(guideRGBA[base + 1])]
            let b = lut[Int(guideRGBA[base + 2])]

            let lmsL = cbrtf(max(0, 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b))
            let lmsM = cbrtf(max(0, 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b))
            let lmsS = cbrtf(max(0, 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b))

            lChannel[i] = 0.2104542553 * lmsL + 0.7936177850 * lmsM - 0.0040720468 * lmsS
            aChannel[i] = 1.9779984951 * lmsL - 2.4285922050 * lmsM + 0.4505937099 * lmsS
            bChannel[i] = 0.0259040371 * lmsL + 0.7827717662 * lmsM - 0.8086757660 * lmsS
        }

        var scratch = [Float](repeating: 0, count: count)
        var temp = [Float](repeating: 0, count: count)

        func box(_ input: [Float]) -> [Float] {
            boxFilter(input, width: width, height: height, radius: radius, scratch: &scratch)
        }

        let meanL = box(lChannel)
        let meanA = box(aChannel)
        let meanB = box(bChannel)
        let meanP = box(mask)

        func productBox(_ u: [Float], _ v: [Float]) -> [Float] {
            for i in 0..<count { temp[i] = u[i] * v[i] }
            return boxFilter(temp, width: width, height: height, radius: radius, scratch: &scratch)
        }

        let corrLP = productBox(lChannel, mask)
        let corrAP = productBox(aChannel, mask)
        let corrBP = productBox(bChannel, mask)

        let corrLL = productBox(lChannel, lChannel)
        let corrLA = productBox(lChannel, aChannel)
        let corrLB = productBox(lChannel, bChannel)
        let corrAA = productBox(aChannel, aChannel)
        let corrAB = productBox(aChannel, bChannel)
        let corrBB = productBox(bChannel, bChannel)

        var coeffL = [Float](repeating: 0, count: count)
        var coeffA = [Float](repeating: 0, count: count)
        var coeffB = [Float](repeating: 0, count: count)
        var bias = [Float](repeating: 0, count: count)

        let eps = Double(max(epsilon, 1e-7))
        for i in 0..<count {
            let mL = Double(meanL[i])
            let mA = Double(meanA[i])
            let mB = Double(meanB[i])
            let mP = Double(meanP[i])

            let covLP = Double(corrLP[i]) - mL * mP
            let covAP = Double(corrAP[i]) - mA * mP
            let covBP = Double(corrBP[i]) - mB * mP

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
                let aL = (c00 * covLP + c01 * covAP + c02 * covBP) * invDet
                let aA = (c01 * covLP + c11 * covAP + c12 * covBP) * invDet
                let aB = (c02 * covLP + c12 * covAP + c22 * covBP) * invDet
                coeffL[i] = Float(aL)
                coeffA[i] = Float(aA)
                coeffB[i] = Float(aB)
                bias[i] = Float(mP - (aL * mL + aA * mA + aB * mB))
            } else {
                bias[i] = Float(mP)
            }
        }

        let meanCoeffL = box(coeffL)
        let meanCoeffA = box(coeffA)
        let meanCoeffB = box(coeffB)
        let meanBias = box(bias)

        var output = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let value = meanCoeffL[i] * lChannel[i]
                + meanCoeffA[i] * aChannel[i]
                + meanCoeffB[i] * bChannel[i]
                + meanBias[i]
            output[i] = min(max(value, 0), 1)
        }
        return output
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
    static func renderImageNetNormalizedNCHW(
        from image: CIImage,
        side: Int,
        context: CIContext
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
