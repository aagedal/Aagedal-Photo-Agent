import Accelerate
import CoreGraphics
import CoreImage
import ImageIO
import Metal
import UniformTypeIdentifiers

/// Pre-scaled, matte-composited 8-bit sRGB luminance buffer reused across Level Sweep slider
/// updates so scrubbing evaluates only a 256-byte lookup table per pixel.
nonisolated struct AnalysisLevelSweepLuminancePlane: Sendable {
    let width: Int
    let height: Int
    let pixels: Data
}

/// Produces geometry-preserving channel, luminance, alpha, edge, and compression-residual visualizations
/// for Pixel Analysis.
///
/// Core Image evaluates the color matrix in an extended-linear sRGB working space. Rendering
/// back to the source image's color space applies the appropriate display transfer function,
/// making the output a view of linear channel energy rather than encoded component bytes.
nonisolated enum AnalysisPixelViewRenderer {
    private static let linearWorkingColorSpace =
        CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
    private static let outputColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB)

    static func render(_ source: CGImage, mode: AnalysisPixelViewMode) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        guard mode != .normal else { return source }
        guard let linearWorkingColorSpace else { return nil }

        if mode == .noiseResidual || mode == .levelSweep || mode == .cloneDetection {
            return renderForensicView(source, mode: mode)
        }

        if mode == .compressionResidual {
            return renderCompressionResidual(
                source,
                configuration: .standard,
                linearWorkingColorSpace: linearWorkingColorSpace
            )
        }

        if mode == .alpha {
            return renderAlpha(
                source,
                linearWorkingColorSpace: linearWorkingColorSpace
            )
        }

        if mode == .edges {
            return renderEdges(
                source,
                linearWorkingColorSpace: linearWorkingColorSpace
            )
        }

        let input = CIImage(cgImage: source)
        let weights = grayscaleWeights(for: mode)
        let output = input.applyingFilter(
            "CIColorMatrix",
            parameters: [
                "inputRVector": CIVector(
                    x: weights.red,
                    y: weights.green,
                    z: weights.blue,
                    w: 0
                ),
                "inputGVector": CIVector(
                    x: weights.red,
                    y: weights.green,
                    z: weights.blue,
                    w: 0
                ),
                "inputBVector": CIVector(
                    x: weights.red,
                    y: weights.green,
                    z: weights.blue,
                    w: 0
                ),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
            ]
        )

        let outputColorSpace = source.colorSpace
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? linearWorkingColorSpace
        // Keep HDR/16-bit preview headroom for channel and luminance inspection. An RGBA8
        // destination clamps extended-linear values above reference white, which can hide the
        // very highlight detail these views are intended to expose. Ordinary 8-bit SDR sources
        // retain the smaller display-ready representation.
        let renderFormat: CIFormat = source.bitsPerComponent > 8 ? .RGBAh : .RGBA8
        guard let rendered = linearContext.createCGImage(
            output,
            from: input.extent,
            format: renderFormat,
            colorSpace: outputColorSpace
        ) else {
            return nil
        }
        let displayReady: CGImage
        if #available(macOS 15.0, *), source.contentHeadroom > 1 {
            displayReady = CGImageCreateCopyWithContentHeadroom(
                source.contentHeadroom,
                rendered
            ) ?? rendered
        } else {
            displayReady = rendered
        }
        return Task.isCancelled ? nil : displayReady
    }

    /// Renders alpha as an opaque grayscale coverage mask so transparency remains visible even
    /// when the workspace checkerboard or a downstream display surface changes.
    private static func renderAlpha(
        _ source: CGImage,
        linearWorkingColorSpace: CGColorSpace
    ) -> CGImage? {
        let input = CIImage(cgImage: source)
        let output = input.applyingFilter(
            "CIColorMatrix",
            parameters: [
                "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)
            ]
        )
        return renderSDR(
            output,
            extent: input.extent,
            linearWorkingColorSpace: linearWorkingColorSpace
        )
    }

    /// A fixed-parameter edge-strength view. This is intentionally display-referred and SDR:
    /// it is a visual aid for locating boundaries, sharpening halos, and texture transitions,
    /// not a measurement of scene-linear energy.
    private static func renderEdges(
        _ source: CGImage,
        linearWorkingColorSpace: CGColorSpace
    ) -> CGImage? {
        let input = CIImage(cgImage: source)
        let output = input.applyingFilter(
            "CIEdges",
            parameters: [kCIInputIntensityKey: 3.0]
        )
        return renderSDR(
            output,
            extent: input.extent,
            linearWorkingColorSpace: linearWorkingColorSpace
        )
    }

    private static func renderSDR(
        _ image: CIImage,
        extent: CGRect,
        linearWorkingColorSpace: CGColorSpace
    ) -> CGImage? {
        guard let outputColorSpace else { return nil }
        let rendered = linearContext.createCGImage(
            image,
            from: extent,
            format: .RGBA8,
            colorSpace: outputColorSpace
        )
        return Task.isCancelled ? nil : rendered
    }

    private static func renderCompressionResidual(
        _ source: CGImage,
        configuration: AnalysisCompressionResidualConfiguration,
        linearWorkingColorSpace: CGColorSpace
    ) -> CGImage? {
        guard !Task.isCancelled,
              let outputColorSpace,
              let normalized = normalizedJPEGInput(
                  source,
                  alphaMatte: configuration.alphaMatte,
                  outputColorSpace: outputColorSpace,
                  linearWorkingColorSpace: linearWorkingColorSpace
              ),
              !Task.isCancelled,
              let recompressed = jpegReencode(
                  normalized,
                  quality: configuration.jpegQuality
              ),
              !Task.isCancelled else {
            return nil
        }

        let extent = CGRect(
            x: 0,
            y: 0,
            width: normalized.width,
            height: normalized.height
        )
        let original = CIImage(cgImage: normalized)
        let jpeg = CIImage(cgImage: recompressed)
        let difference = original.applyingFilter(
            "CIDifferenceBlendMode",
            parameters: [kCIInputBackgroundImageKey: jpeg]
        )
        let gain = configuration.differenceGain
        let amplified = difference.applyingFilter(
            "CIColorMatrix",
            parameters: [
                "inputRVector": CIVector(x: gain, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: gain, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: gain, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)
            ]
        )
        let rendered = linearContext.createCGImage(
            amplified,
            from: extent,
            format: .RGBA8,
            colorSpace: outputColorSpace
        )
        return Task.isCancelled ? nil : rendered
    }

    /// Converts all inputs to the same opaque sRGB raster before JPEG encoding. JPEG has no
    /// alpha channel, so a fixed neutral matte avoids encoder-dependent transparency handling.
    private static func normalizedJPEGInput(
        _ source: CGImage,
        alphaMatte: CGFloat,
        outputColorSpace: CGColorSpace,
        linearWorkingColorSpace: CGColorSpace
    ) -> CGImage? {
        let input = CIImage(cgImage: source)
        guard let matteCGColor = CGColor(
            colorSpace: outputColorSpace,
            components: [alphaMatte, alphaMatte, alphaMatte, 1]
        ) else {
            return nil
        }
        let matte = CIImage(
            color: CIColor(cgColor: matteCGColor)
        ).cropped(to: input.extent)
        let flattened = input.composited(over: matte)
        return linearContext.createCGImage(
            flattened,
            from: input.extent,
            format: .RGBA8,
            colorSpace: outputColorSpace
        )
    }

    private static func jpegReencode(_ image: CGImage, quality: Double) -> CGImage? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(
            destination,
            image,
            [
                kCGImageDestinationLossyCompressionQuality: quality,
                kCGImagePropertyJFIFDictionary: [
                    kCGImagePropertyJFIFIsProgressive: false
                ]
            ] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination),
              let source = CGImageSourceCreateWithData(data, nil) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(
            source,
            0,
            [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        )
    }

    /// Shared linear-working Core Image context reused by channel, SDR, and compression-residual
    /// renders so repeated renders never churn Metal binary cache handles.
    private static let linearContext: CIContext = {
        let linearSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        let options: [CIContextOption: Any] = [
            .workingColorSpace: linearSpace,
            .cacheIntermediates: false
        ]
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: options)
        }
        return CIContext(options: options)
    }()

    /// Shared Metal-backed Core Image context avoids rebuilding CPU luminance buffers
    /// for each slider update. Core Image can fall back when Metal is unavailable.
    private static let forensicContext: CIContext = {
        let options: [CIContextOption: Any] = [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            .outputColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            .cacheIntermediates: true
        ]
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: options)
        }
        return CIContext(options: options)
    }()

    private static let forensicContextPressureRegistration: ImageMemoryCoordinator.Registration =
        ImageMemoryCoordinator.shared.registerPressureEviction(level: .critical) {
            forensicContext.clearCaches()
        }

    private static let levelSweepGrayColorSpace =
        CGColorSpace(name: CGColorSpace.genericGrayGamma2_2) ?? CGColorSpaceCreateDeviceGray()

    /// Builds a bounded 8-bit sRGB luminance plane composited over mid-gray so repeated Level
    /// Sweep slider ticks can evaluate a 256-byte lookup table without re-uploading or rescaling.
    static func makeLevelSweepLuminancePlane(
        _ source: CGImage,
        maximumPixelSize: Int
    ) -> AnalysisLevelSweepLuminancePlane? {
        guard !Task.isCancelled, let outputColorSpace else { return nil }
        let scale = min(1, CGFloat(maximumPixelSize) / CGFloat(max(source.width, source.height)))
        let width = max(1, Int((CGFloat(source.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(source.height) * scale).rounded()))
        let rgbaRowBytes = width * 4
        var rgba = [UInt8](repeating: 0, count: rgbaRowBytes * height)
        let drew: Bool = rgba.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: rgbaRowBytes,
                      space: outputColorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            context.setFillColor(CGColor(colorSpace: outputColorSpace, components: [0.5, 0.5, 0.5, 1])!)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.interpolationQuality = scale < 1 ? .medium : .none
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew, !Task.isCancelled else { return nil }

        var lumaData = Data(count: width * height)
        let matrix: [Int16] = [54, 183, 19, 0]
        let status: vImage_Error = rgba.withUnsafeMutableBytes { srcRaw in
            lumaData.withUnsafeMutableBytes { dstRaw in
                var srcBuffer = vImage_Buffer(
                    data: srcRaw.baseAddress,
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: rgbaRowBytes
                )
                var dstBuffer = vImage_Buffer(
                    data: dstRaw.baseAddress,
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: width
                )
                return vImageMatrixMultiply_ARGB8888ToPlanar8(
                    &srcBuffer,
                    &dstBuffer,
                    matrix,
                    256,
                    nil,
                    128,
                    vImage_Flags(kvImageNoFlags)
                )
            }
        }
        guard status == kvImageNoError, !Task.isCancelled else { return nil }
        return AnalysisLevelSweepLuminancePlane(width: width, height: height, pixels: lumaData)
    }

    /// Evaluates the 32-level brightness window centered on `level` from a cached luminance plane
    /// via a SIMD-accelerated 256-byte lookup table.
    static func renderLevelSweep(
        from plane: AnalysisLevelSweepLuminancePlane,
        level: Int
    ) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let clampedLevel = min(255, max(0, level))
        let low = clampedLevel - 16
        var lut = [UInt8](repeating: 0, count: 256)
        for value in 0..<256 {
            let scaled = ((value - low) * 255 + 16) / 32
            lut[value] = UInt8(min(255, max(0, scaled)))
        }

        let pixelCount = plane.width * plane.height
        var outputData = Data(count: pixelCount)
        let status: vImage_Error = plane.pixels.withUnsafeBytes { srcRaw in
            outputData.withUnsafeMutableBytes { dstRaw in
                var srcBuffer = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcRaw.baseAddress),
                    height: vImagePixelCount(plane.height),
                    width: vImagePixelCount(plane.width),
                    rowBytes: plane.width
                )
                var dstBuffer = vImage_Buffer(
                    data: dstRaw.baseAddress,
                    height: vImagePixelCount(plane.height),
                    width: vImagePixelCount(plane.width),
                    rowBytes: plane.width
                )
                return vImageTableLookUp_Planar8(
                    &srcBuffer,
                    &dstBuffer,
                    &lut,
                    vImage_Flags(kvImageNoFlags)
                )
            }
        }
        guard status == kvImageNoError, !Task.isCancelled,
              let provider = CGDataProvider(data: outputData as CFData) else {
            return nil
        }
        return CGImage(
            width: plane.width,
            height: plane.height,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: plane.width,
            space: levelSweepGrayColorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private static func renderLevelSweep(_ source: CGImage, level: Int, maximumPixelSize: Int) -> CGImage? {
        guard let plane = makeLevelSweepLuminancePlane(source, maximumPixelSize: maximumPixelSize) else {
            return nil
        }
        return renderLevelSweep(from: plane, level: level)
    }

    private static func renderNoiseResidual(_ source: CGImage) -> CGImage? {
        _ = forensicContextPressureRegistration
        guard !Task.isCancelled, let outputColorSpace else { return nil }
        let scale = min(1, 2048 / CGFloat(max(source.width, source.height)))
        let base = CIImage(cgImage: source)
        let scaled = scale < 1
            ? base.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            : base
        let extent = scaled.extent.integral
        let matte = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: extent)
        let weights = CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)
        let luminance = scaled.composited(over: matte).applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": weights, "inputGVector": weights, "inputBVector": weights
        ])
        let median = luminance.clampedToExtent().applyingFilter("CIMedianFilter").cropped(to: extent)
        let residual = luminance.applyingFilter("CIDifferenceBlendMode", parameters: [
            kCIInputBackgroundImageKey: median
        ]).applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 8, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 8, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 8, w: 0)
        ])
        let result = forensicContext.createCGImage(residual, from: extent,
                                                   format: .RGBA8, colorSpace: outputColorSpace)
        return Task.isCancelled ? nil : result
    }

    /// Bounded SDR inspection aids. The raster preserves the source aspect ratio and
    /// normalized coordinates; it is never used as source-bound measurement evidence.
    static func renderForensicView(
        _ source: CGImage, mode: AnalysisPixelViewMode, level: Int = 128, maximumPixelSize: Int = 2048
    ) -> CGImage? {
        if mode == .levelSweep { return renderLevelSweep(source, level: level, maximumPixelSize: maximumPixelSize) }
        if mode == .noiseResidual { return renderNoiseResidual(source) }
        let maximum = mode == .cloneDetection ? 1024 : 2048
        let scale = min(1, Double(maximum) / Double(max(source.width, source.height)))
        let width = max(1, Int((Double(source.width) * scale).rounded()))
        let height = max(1, Int((Double(source.height) * scale).rounded()))
        guard let colorSpace = outputColorSpace,
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return nil }
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        var luminance = [UInt8](repeating: 0, count: width * height)
        let matrix: [Int16] = [54, 183, 19, 0]
        let lumaStatus: vImage_Error = luminance.withUnsafeMutableBufferPointer { dstPtr in
            var srcBuffer = vImage_Buffer(
                data: bytes,
                height: vImagePixelCount(height),
                width: vImagePixelCount(width),
                rowBytes: width * 4
            )
            var dstBuffer = vImage_Buffer(
                data: dstPtr.baseAddress,
                height: vImagePixelCount(height),
                width: vImagePixelCount(width),
                rowBytes: width
            )
            return vImageMatrixMultiply_ARGB8888ToPlanar8(
                &srcBuffer,
                &dstBuffer,
                matrix,
                256,
                nil,
                0,
                vImage_Flags(kvImageNoFlags)
            )
        }
        guard lumaStatus == kvImageNoError, !Task.isCancelled else { return nil }

        if mode == .cloneDetection, width >= 8, height >= 8 {
            struct Block {
                let x: Int
                let y: Int
                let descriptor: SIMD16<UInt8>
            }
            struct Match {
                let first: Block
                let second: Block
            }
            let estimatedBlocks = ((height - 8) / 4 + 1) * ((width - 8) / 4 + 1)
            var buckets: [UInt64: [Block]] = [:]
            buckets.reserveCapacity(min(estimatedBlocks, 65_536))
            var groups: [Int: [Match]] = [:]
            var matchCount = 0
            var visited = Set<Int>()
            visited.reserveCapacity(64)
            let signatureIndices: (Int, Int, Int, Int, Int, Int, Int, Int) = (0, 2, 5, 7, 8, 10, 13, 15)

            luminance.withUnsafeBufferPointer { luma in
                guard let lumaBase = luma.baseAddress else { return }
                for y in stride(from: 0, through: height - 8, by: 4) {
                    guard !Task.isCancelled else { return }
                    for x in stride(from: 0, through: width - 8, by: 4) {
                        var descriptor = SIMD16<UInt8>()
                        var minVal = 255
                        var maxVal = 0
                        var lane = 0
                        // Cell averages tolerate noise/recompression better than exact pixels.
                        for dy in stride(from: 0, to: 8, by: 2) {
                            let row0 = (y + dy) * width + x
                            let row1 = row0 + width
                            for dx in stride(from: 0, to: 8, by: 2) {
                                let total = Int(lumaBase[row0 + dx])
                                    + Int(lumaBase[row0 + dx + 1])
                                    + Int(lumaBase[row1 + dx])
                                    + Int(lumaBase[row1 + dx + 1])
                                let avg = total >> 2
                                descriptor[lane] = UInt8(avg)
                                if avg < minVal { minVal = avg }
                                if avg > maxVal { maxVal = avg }
                                lane += 1
                            }
                        }
                        guard maxVal - minVal >= 24 else { continue }
                        let block = Block(x: x, y: y, descriptor: descriptor)
                        visited.removeAll(keepingCapacity: true)

                        // Offset quantizers reduce boundary misses. Confirm every candidate
                        // against all sixteen unquantized cells before accepting it.
                        for pass in 0..<2 {
                            let offset = pass == 0 ? 0 : 16
                            var signature: UInt64 = 0
                            signature = (signature << 4) | UInt64((Int(descriptor[signatureIndices.0]) + offset) >> 5)
                            signature = (signature << 4) | UInt64((Int(descriptor[signatureIndices.1]) + offset) >> 5)
                            signature = (signature << 4) | UInt64((Int(descriptor[signatureIndices.2]) + offset) >> 5)
                            signature = (signature << 4) | UInt64((Int(descriptor[signatureIndices.3]) + offset) >> 5)
                            signature = (signature << 4) | UInt64((Int(descriptor[signatureIndices.4]) + offset) >> 5)
                            signature = (signature << 4) | UInt64((Int(descriptor[signatureIndices.5]) + offset) >> 5)
                            signature = (signature << 4) | UInt64((Int(descriptor[signatureIndices.6]) + offset) >> 5)
                            signature = (signature << 4) | UInt64((Int(descriptor[signatureIndices.7]) + offset) >> 5)
                            signature |= UInt64(pass) << 40

                            if let candidates = buckets[signature] {
                                for candidate in candidates {
                                    guard abs(candidate.x - x) >= 16 || abs(candidate.y - y) >= 16,
                                          visited.insert(candidate.y * width + candidate.x).inserted else {
                                        continue
                                    }
                                    var totalError = 0
                                    var matched = true
                                    for i in 0..<16 {
                                        let diff = abs(Int(descriptor[i]) - Int(candidate.descriptor[i]))
                                        if diff > 24 {
                                            matched = false
                                            break
                                        }
                                        totalError += diff
                                        if totalError > 160 {
                                            matched = false
                                            break
                                        }
                                    }
                                    guard matched else { continue }
                                    let displacement = (y - candidate.y) * (width * 2 + 1) + x - candidate.x
                                    if matchCount < 100_000, groups[displacement, default: []].count < 4096 {
                                        matchCount += 1
                                        groups[displacement, default: []].append(
                                            Match(first: candidate, second: block)
                                        )
                                    }
                                }
                                if candidates.count < 32 {
                                    buckets[signature]?.append(block)
                                }
                            } else {
                                buckets[signature] = [block]
                            }
                        }
                    }
                }
            }

            guard !Task.isCancelled else { return nil }
            let confirmedGroups = groups.values.filter { $0.count >= 3 }
            if !confirmedGroups.isEmpty {
                let original = Array(UnsafeBufferPointer(start: bytes, count: width * height * 4))
                // Multiple matches with the same translation suppress isolated coincidences.
                for matches in confirmedGroups {
                    guard !Task.isCancelled else { return nil }
                    for match in matches {
                        for block in [match.first, match.second] {
                            for dy in 0..<8 {
                                let rowOffset = (block.y + dy) * width + block.x
                                for dx in 0..<8 {
                                    let i = (rowOffset + dx) * 4
                                    bytes[i] = original[i] >> 1
                                    bytes[i + 1] = 180 + (original[i + 1] >> 2)
                                    bytes[i + 2] = 180 + (original[i + 2] >> 2)
                                }
                            }
                        }
                    }
                }
            }
        }
        return Task.isCancelled ? nil : context.makeImage()
    }

    private static func grayscaleWeights(
        for mode: AnalysisPixelViewMode
    ) -> (red: CGFloat, green: CGFloat, blue: CGFloat) {
        switch mode {
        case .normal:
            (1, 1, 1)
        case .red:
            (1, 0, 0)
        case .green:
            (0, 1, 0)
        case .blue:
            (0, 0, 1)
        case .luminance:
            (0.2126, 0.7152, 0.0722)
        case .alpha, .edges, .compressionResidual, .noiseResidual, .levelSweep, .cloneDetection:
            (1, 1, 1)
        }
    }
}
