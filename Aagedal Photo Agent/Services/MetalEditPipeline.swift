import Accelerate
import CoreImage
import Metal
import MetalKit
import os

/// Process-wide cache of compiled Metal pipeline states and default libraries, keyed by
/// `MTLDevice.registryID`. Reusing compiled states across live Develop, Clean Feed, offscreen
/// export, and scope pipeline instances eliminates repeated shader compilation hitches and
/// prevents Metal's on-disk LMDB shader binary cache from thrashing (`MDB_MAP_FULL`).
nonisolated final class MetalPipelineStateCache: @unchecked Sendable {
    static let shared = MetalPipelineStateCache()

    private struct ComputeKey: Hashable {
        let registryID: UInt64
        let functionName: String
    }

    private struct RenderKey: Hashable {
        let registryID: UInt64
        let vertexName: String
        let fragmentName: String
        let pixelFormat: UInt
    }

    private struct CIContextKey: Hashable {
        let registryID: UInt64
        let purpose: String
        let cacheIntermediates: Bool
    }

    private let lock = NSLock()
    private var libraries: [UInt64: MTLLibrary] = [:]
    private var computeStates: [ComputeKey: MTLComputePipelineState] = [:]
    private var renderStates: [RenderKey: MTLRenderPipelineState] = [:]
    private var ciContexts: [CIContextKey: CIContext] = [:]
    private var prewarmedDeviceIDs: Set<UInt64> = []
    private var inFlightPrewarmDeviceIDs: Set<UInt64> = []

    /// All compute shader entry points required by `MetalEditPipeline` and `MetalScopePipeline`.
    static let developAndScopeComputeFunctionNames: [String] =
        ["editAdjustments"]
        + RedactKernel.allCases.map(\.functionName)
        + [
            "stampBrush",
            "clearBrushAlpha",
            "clearBrushRegion",
            "compositeBrushStroke",
            "compositeBrushStrokeFromBase",
            "blitRasterMask",
            "buildLuminanceMatte",
            "blurLuminanceMatte1D",
            "waveformAccumulate",
            "paradeAccumulate",
            "vectorscopeAccumulate",
            "chromaticityAccumulate",
            "waveformRender",
            "paradeRender",
            "vectorscopeRender",
            "chromaticityBackground",
            "chromaticityRender",
            "scopeFindMaxCount",
        ]

    /// Compiles every Develop and Scope Metal pipeline state off the main thread so the first
    /// entry into Develop never stalls `@MainActor` on shader compilation. Safe to call from
    /// any thread and deduplicated per `MTLDevice`.
    func prewarmDevelopAndScopePipelines(device: MTLDevice) {
        let id = device.registryID
        let shouldRun = lock.withLock { () -> Bool in
            if prewarmedDeviceIDs.contains(id) || inFlightPrewarmDeviceIDs.contains(id) {
                return false
            }
            inFlightPrewarmDeviceIDs.insert(id)
            return true
        }
        guard shouldRun else { return }
        defer {
            _ = lock.withLock {
                inFlightPrewarmDeviceIDs.remove(id)
            }
        }
        _ = defaultLibrary(for: device)
        for name in Self.developAndScopeComputeFunctionNames {
            _ = computePipelineState(device: device, functionName: name)
        }
        _ = renderPipelineState(
            device: device,
            vertexName: "scopeBlitVertex",
            fragmentName: "scopeBlitFragment",
            pixelFormat: .bgra8Unorm
        )
        MetalEditPipeline.prewarmStaticTables()
        _ = lock.withLock {
            prewarmedDeviceIDs.insert(id)
        }
    }

    func hasPrewarmedDevelopAndScopePipelines(for device: MTLDevice) -> Bool {
        lock.withLock { prewarmedDeviceIDs.contains(device.registryID) }
    }

    func defaultLibrary(for device: MTLDevice) -> MTLLibrary? {
        let id = device.registryID
        if let cached = lock.withLock({ libraries[id] }) {
            return cached
        }
        guard let library = device.makeDefaultLibrary() else { return nil }
        return lock.withLock {
            if let existing = libraries[id] { return existing }
            libraries[id] = library
            return library
        }
    }

    func computePipelineState(
        device: MTLDevice,
        functionName: String
    ) -> MTLComputePipelineState? {
        let key = ComputeKey(registryID: device.registryID, functionName: functionName)
        if let cached = lock.withLock({ computeStates[key] }) {
            return cached
        }
        guard let library = defaultLibrary(for: device),
              let function = library.makeFunction(name: functionName),
              let state = try? device.makeComputePipelineState(function: function) else {
            return nil
        }
        return lock.withLock {
            if let existing = computeStates[key] { return existing }
            computeStates[key] = state
            return state
        }
    }

    func renderPipelineState(
        device: MTLDevice,
        vertexName: String,
        fragmentName: String,
        pixelFormat: MTLPixelFormat
    ) -> MTLRenderPipelineState? {
        let key = RenderKey(
            registryID: device.registryID,
            vertexName: vertexName,
            fragmentName: fragmentName,
            pixelFormat: pixelFormat.rawValue
        )
        if let cached = lock.withLock({ renderStates[key] }) {
            return cached
        }
        guard let library = defaultLibrary(for: device),
              let vertexFunc = library.makeFunction(name: vertexName),
              let fragmentFunc = library.makeFunction(name: fragmentName) else {
            return nil
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertexFunc
        descriptor.fragmentFunction = fragmentFunc
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        guard let state = try? device.makeRenderPipelineState(descriptor: descriptor) else {
            return nil
        }
        return lock.withLock {
            if let existing = renderStates[key] { return existing }
            renderStates[key] = state
            return state
        }
    }

    /// Pools thread-safe `CIContext(mtlDevice:)` instances per device/purpose so creating live,
    /// Clean Feed, export, and test `MetalEditPipeline`s does not multiply Core Image Metal
    /// shader caches (`MDB_MAP_FULL`).
    func ciContext(
        device: MTLDevice,
        purpose: String,
        workingFormat: CIFormat,
        workingColorSpace: CGColorSpace,
        cacheIntermediates: Bool
    ) -> CIContext {
        let key = CIContextKey(
            registryID: device.registryID,
            purpose: purpose,
            cacheIntermediates: cacheIntermediates
        )
        if let cached = lock.withLock({ ciContexts[key] }) {
            return cached
        }
        let created = CIContext(mtlDevice: device, options: [
            .workingFormat: workingFormat,
            .workingColorSpace: workingColorSpace,
            .cacheIntermediates: cacheIntermediates,
        ])
        return lock.withLock {
            if let existing = ciContexts[key] { return existing }
            ciContexts[key] = created
            return created
        }
    }
}
import QuartzCore
import simd
import Synchronization

nonisolated private let metalPipelineLog = Logger(
    subsystem: "com.aagedal.photo-agent", category: "MetalEditPipeline"
)

/// Executes asynchronous offscreen requests on the same serial queue as the synchronous
/// facade. Actor jobs retain caller priority, task-local values and cancellation while GPU
/// waits occupy a Dispatch thread. Already-running GPU commands finish before the next
/// request may reuse the pipeline; cancelled pixels never leave this boundary.
actor MetalOffscreenRenderWorker {
    nonisolated let renderQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        renderQueue.asUnownedSerialExecutor()
    }

    init(renderQueue: DispatchSerialQueue) {
        self.renderQueue = renderQueue
    }

    func render(_ operation: @Sendable () -> CIImage?) -> CIImage? {
        guard !Task.isCancelled else { return nil }
        let rendered = operation()
        return Task.isCancelled ? nil : rendered
    }
}

/// GPU mask parameters matching the Metal `MaskParams` struct.
struct MaskParams {
    var center: SIMD2<Float> = .zero
    var radii: SIMD2<Float> = SIMD2<Float>(0.15, 0.10)
    var rotation: Float = 0
    var feather: Float = 0.5
    var inverted: Float = 0
    var amount: Float = 1.0

    var exposure: Float = 0
    var contrast: Float = 0
    var highlights: Float = 0
    var shadows: Float = 0
    var whites: Float = 0
    var blacks: Float = 0
    var saturation: Float = 1
    var vibrance: Float = 0
    var activeFlags: UInt32 = 0  // bit8=anonymizer, bit9=temperature, bit10=tint, bit11=dehaze, bit12=luminanceRange
    var anonymizerAmount: Float = 0
    var anonymizerBlackOut: Float = 0
    var temperature: Float = 0
    var tint: Float = 0
    var cornerRadius: Float = 1 // 1 = ACR ellipse, 0 = Photo Agent rectangle
    var maskType: UInt32 = 0   // 0 = ellipse, 1 = raster alpha, 2 = full-frame, 3 = color transform, 4 = linear gradient
    var brushLayer: UInt32 = 0 // slice into the brush alpha array (maskType == 1) or color LUTs (maskType == 3)
    var dehaze: Float = 0
    var lumMin: Float = 0
    var lumMax: Float = 1
    var lumFeatherLow: Float = 0.1
    var lumFeatherHigh: Float = 0.1
    var lumSpatialFeather: Float = 0
}

/// GPU brush-dab parameters matching the Metal `BrushDabParams` struct. One dispatch per dab,
/// uploaded via `setBytes` (not a shared buffer) so consecutive dabs in one command buffer
/// don't alias each other's parameters.
struct BrushDabParams {
    var center: SIMD2<Float> = .zero
    var radiusPx: Float = 0
    var hardness: Float = 0.5
    var flow: Float = 1.0
    var density: Float = 1.0
    var erase: UInt32 = 0
    var layer: UInt32 = 0
    var originPx: SIMD2<UInt32> = .zero
    var weight: Float = 1.0
    var accumulateMode: UInt32 = 0
}

/// One slice in the shared raster-alpha array. Brush strokes and AI-selected subject mattes use
/// the same downstream sampling path; they differ only in how a slice is populated.
/// Which offscreen engine serves a render. Export renders are full resolution and can
/// queue back to back for a whole batch; on the shared FIFO queue every visible grid
/// thumbnail, filmstrip render and full-screen prefetch waited behind them. Exports run on
/// their own engine (queue, command queue, scratch textures) so interactive renders
/// interleave on the GPU instead. Set with `OffscreenRenderLane.$current.withValue(.export)`.
/// Top-level and nonisolated: a `@TaskLocal` static on the MainActor-default
/// `MetalEditPipeline` gets a main-actor `$` accessor, which nonisolated code can't use.
nonisolated enum OffscreenRenderLane: Sendable {
    case interactive
    case export

    @TaskLocal static var current: OffscreenRenderLane = .interactive
}

nonisolated enum MaskAlphaSource: Sendable, Equatable {
    case brush(BrushMaskGeometry)
    case ai(AIMaskGeometry)
    case aiWithBrush(AIMaskGeometry, BrushMaskGeometry)

    var aiMask: AIMaskGeometry? {
        switch self {
        case .brush: return nil
        case .ai(let mask), .aiWithBrush(let mask, _): return mask
        }
    }
}

nonisolated struct ParsedCubeLUT: Sendable, Equatable {
    var title: String?
    var size: Int
    var domainMin: SIMD3<Float>
    var domainMax: SIMD3<Float>
    /// IRIDAS/Resolve `.cube` ordering: red changes fastest, then green, then blue.
    var values: [SIMD3<Float>]

    func value(red: Int, green: Int, blue: Int) -> SIMD3<Float> {
        values[red + green * size + blue * size * size]
    }

    /// Resamples arbitrary supported cube dimensions into the pipeline's fixed-size texture.
    /// Each returned item is one blue-axis slice containing RGBA floats in row-major red/green.
    func resampledSlices(size outputSize: Int) -> [[Float]] {
        let sourceMax = Float(size - 1)
        let outputMax = Float(max(outputSize - 1, 1))
        var slices: [[Float]] = []
        slices.reserveCapacity(outputSize)
        for blue in 0..<outputSize {
            var slice = [Float](repeating: 0, count: outputSize * outputSize * 4)
            let bz = Float(blue) / outputMax * sourceMax
            let b0 = min(Int(floor(bz)), size - 1)
            let b1 = min(b0 + 1, size - 1)
            let bt = bz - Float(b0)
            for green in 0..<outputSize {
                let gy = Float(green) / outputMax * sourceMax
                let g0 = min(Int(floor(gy)), size - 1)
                let g1 = min(g0 + 1, size - 1)
                let gt = gy - Float(g0)
                for red in 0..<outputSize {
                    let rx = Float(red) / outputMax * sourceMax
                    let r0 = min(Int(floor(rx)), size - 1)
                    let r1 = min(r0 + 1, size - 1)
                    let rt = rx - Float(r0)
                    func mix(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> {
                        a + (b - a) * t
                    }
                    let c00 = mix(value(red: r0, green: g0, blue: b0),
                                  value(red: r1, green: g0, blue: b0), rt)
                    let c10 = mix(value(red: r0, green: g1, blue: b0),
                                  value(red: r1, green: g1, blue: b0), rt)
                    let c01 = mix(value(red: r0, green: g0, blue: b1),
                                  value(red: r1, green: g0, blue: b1), rt)
                    let c11 = mix(value(red: r0, green: g1, blue: b1),
                                  value(red: r1, green: g1, blue: b1), rt)
                    let result = mix(mix(c00, c10, gt), mix(c01, c11, gt), bt)
                    let offset = (green * outputSize + red) * 4
                    slice[offset] = result.x
                    slice[offset + 1] = result.y
                    slice[offset + 2] = result.z
                    slice[offset + 3] = 1
                }
            }
            slices.append(slice)
        }
        return slices
    }
}

nonisolated struct ColorLUTImportSnapshot: Equatable, Sendable {
    let requestID: UUID
    let sourceURL: URL
    let data: Data
    let byteCount: Int
}

nonisolated enum ColorLUTImportResult: Equatable, Sendable {
    case loaded(ColorLUTImportSnapshot)
    case cancelledBeforeRead(requestID: UUID)
    case cancelledAfterRead(requestID: UUID, sourceURL: URL, byteCount: Int)
}

nonisolated struct ColorLUTImportReader: Sendable {
    let read: @Sendable (URL) throws -> Data

    static let system = ColorLUTImportReader { url in
        try Data(contentsOf: url, options: .mappedIfSafe)
    }
}

/// Serializes user-selected LUT reads away from MainActor. The Foundation read cannot be
/// preempted once entered, so cancellation before and after that synchronous operation returns
/// distinct immutable evidence and never publishes bytes for a superseded layer request.
actor ColorLUTImportService {
    // Retain the task on a Dispatch worker while synchronous storage access blocks.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    static let shared = ColorLUTImportService()

    private let reader: ColorLUTImportReader

    init(reader: ColorLUTImportReader = .system, filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
        label: "com.aagedal.photo-agent.color-lut-import", qos: .utility
    )) {
        self.reader = reader
        self.filesystemQueue = filesystemQueue
    }

    func loadLUT(
        from sourceURL: URL,
        requestID: UUID
    ) throws -> ColorLUTImportResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeRead(requestID: requestID)
        }

        let data = try reader.read(sourceURL)
        guard !Task.isCancelled else {
            return .cancelledAfterRead(
                requestID: requestID,
                sourceURL: sourceURL,
                byteCount: data.count
            )
        }

        return .loaded(ColorLUTImportSnapshot(
            requestID: requestID,
            sourceURL: sourceURL,
            data: data,
            byteCount: data.count
        ))
    }
}

nonisolated enum CubeLUTParser {
    /// Largest `.cube` file accepted (a 65³ text cube is ~7 MB).
    static let maxFileSize = 8_000_000

    enum ParseError: LocalizedError {
        case tooLarge(Int)
        case notUTF8
        case missingSize
        case unsupportedSize(Int)
        case malformedDirective(String)
        case wrongEntryCount(expected: Int, actual: Int)

        var errorDescription: String? {
            switch self {
            case .tooLarge: return String(localized: "The LUT file is too large (max 8 MB).")
            case .notUTF8: return String(localized: "The LUT is not a UTF-8 .cube file.")
            case .missingSize: return String(localized: "The LUT has no LUT_3D_SIZE directive.")
            case .unsupportedSize(let size): return String(localized: "The LUT size \(size) is unsupported (2…65 expected).")
            case .malformedDirective(let line): return String(localized: "Malformed LUT directive: \(line)")
            case .wrongEntryCount(let expected, let actual):
                return String(localized: "The LUT contains \(actual) color rows; \(expected) were expected.")
            }
        }
    }

    /// Parses on the global concurrent executor so a multi-MB import never blocks the main actor.
    @concurrent
    static func parseOffMain(_ data: Data) async throws -> ParsedCubeLUT {
        try parse(data)
    }

    static func parse(_ data: Data) throws -> ParsedCubeLUT {
        guard data.count <= maxFileSize else { throw ParseError.tooLarge(data.count) }
        guard let text = String(data: data, encoding: .utf8) else {
            throw ParseError.notUTF8
        }
        var title: String?
        var size: Int?
        var domainMin = SIMD3<Float>(repeating: 0)
        var domainMax = SIMD3<Float>(repeating: 1)
        var values: [SIMD3<Float>] = []

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let withoutComment = rawLine.split(separator: "#", maxSplits: 1).first ?? rawLine[...]
            let line = withoutComment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard let first = parts.first else { continue }
            switch first.uppercased() {
            case "TITLE":
                if let firstQuote = line.firstIndex(of: "\""),
                   let lastQuote = line.lastIndex(of: "\""), firstQuote < lastQuote {
                    title = String(line[line.index(after: firstQuote)..<lastQuote])
                }
            case "LUT_3D_SIZE":
                guard parts.count == 2, let parsed = Int(parts[1]) else {
                    throw ParseError.malformedDirective(line)
                }
                guard (2...65).contains(parsed) else { throw ParseError.unsupportedSize(parsed) }
                size = parsed
                values.reserveCapacity(parsed * parsed * parsed)
            case "DOMAIN_MIN", "DOMAIN_MAX":
                guard parts.count == 4,
                      let x = Float(parts[1]), let y = Float(parts[2]), let z = Float(parts[3]),
                      x.isFinite, y.isFinite, z.isFinite else {
                    throw ParseError.malformedDirective(line)
                }
                if first.uppercased() == "DOMAIN_MIN" {
                    domainMin = SIMD3<Float>(x, y, z)
                } else {
                    domainMax = SIMD3<Float>(x, y, z)
                }
            default:
                guard parts.count == 3,
                      let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]),
                      r.isFinite, g.isFinite, b.isFinite else {
                    // Ignore metadata directives this first implementation doesn't consume.
                    if first.first?.isLetter == true { continue }
                    throw ParseError.malformedDirective(line)
                }
                values.append(SIMD3<Float>(r, g, b))
            }
        }

        guard let size else { throw ParseError.missingSize }
        let expected = size * size * size
        guard values.count == expected else {
            throw ParseError.wrongEntryCount(expected: expected, actual: values.count)
        }
        guard all(domainMax .> domainMin) else {
            throw ParseError.malformedDirective("DOMAIN_MAX must be greater than DOMAIN_MIN")
        }
        return ParsedCubeLUT(
            title: title,
            size: size,
            domainMin: domainMin,
            domainMax: domainMax,
            values: values
        )
    }
}

/// Parameters for scaling an AI mask PNG into one full-resolution alpha-array slice.
struct RasterMaskBlitParams {
    var layer: UInt32 = 0
    var rotationSteps: UInt32 = 0
}

/// Shared CPU/cursor description of the Gaussian radial profile implemented by `stampBrush`.
/// The nominal radius is the 50%-coverage circle. Lower hardness moves the full-strength inner
/// radius inward and lengthens the outer tail; rasterization clips only below 1/1024 coverage.
nonisolated enum BrushDabProfile {
    static let minimumAntialiasRadiusPixels = 0.5
    static let gaussianCutoffDistance = 3.45 // C¹-tapered tail reaching exact 0 at 3.45× softness
    static let tenPercentGaussianDistance = 1.8226157288049947 // sqrt(log2(10))

    /// Converts a pixel-space box edge to an `Int` clamped to `0...limit`. Dab centres and radii
    /// come from XMP/JSON sidecars, which only guarantee finite values: a corrupt or third-party
    /// `d 1e19 0.5` record or `Radius="1e16"` would otherwise trap in `Int(_:)` (out of range,
    /// ±infinity, or NaN from `inf - inf`) every time the photo is browsed, opened or exported.
    static func clampedPixelEdge(_ value: Double, limit: Int) -> Int {
        guard !value.isNaN else { return 0 }
        return Int(min(max(value, 0), Double(limit)))
    }

    static func softnessRadius(nominalRadius: Double, hardness: Double) -> Double {
        let clampedHardness = min(max(hardness, 0), 1)
        return nominalRadius * (1 - clampedHardness)
    }

    static func innerRadius(nominalRadius: Double, hardness: Double) -> Double {
        nominalRadius - softnessRadius(nominalRadius: nominalRadius, hardness: hardness)
    }

    static func outerRadius(nominalRadius: Double, hardness: Double) -> Double {
        let softness = softnessRadius(nominalRadius: nominalRadius, hardness: hardness)
        guard softness > minimumAntialiasRadiusPixels else {
            return nominalRadius + minimumAntialiasRadiusPixels
        }
        return innerRadius(nominalRadius: nominalRadius, hardness: hardness)
            + gaussianCutoffDistance * softness
    }

    static func tenPercentRadius(nominalRadius: Double, hardness: Double) -> Double {
        let softness = softnessRadius(nominalRadius: nominalRadius, hardness: hardness)
        return innerRadius(nominalRadius: nominalRadius, hardness: hardness)
            + tenPercentGaussianDistance * softness
    }
}

/// GPU stroke-composite parameters matching the Metal `BrushCompositeParams` struct.
struct BrushCompositeParams {
    var layer: UInt32 = 0
    var erase: UInt32 = 0
    var originPx: SIMD2<UInt32> = .zero
    var flow: Float = 1.0
    var density: Float = 1.0
    var useOddsEnvelope: UInt32 = 0
    var _pad: UInt32 = 0
}

struct LuminanceMatteBuildParams {
    var lumMin: Float = 0
    var lumMax: Float = 1
    var lumFeatherLow: Float = 0.1
    var lumFeatherHigh: Float = 0.1
    var width: UInt32 = 0
    var height: UInt32 = 0
    var _pad0: UInt32 = 0
    var _pad1: UInt32 = 0
}

struct LuminanceMatteBlurParams {
    var width: UInt32 = 0
    var height: UInt32 = 0
    var axis: UInt32 = 0
    var radius: Int32 = 1
    var invTwoSigmaSq: Float = 0.5
    var _pad0: Float = 0
    var _pad1: Float = 0
    var _pad2: Float = 0
}

/// GPU watermark-layer parameters matching the Metal `WatermarkParams` struct.
struct WatermarkParams {
    var center: SIMD2<Float> = .zero
    var halfExtent: SIMD2<Float> = .zero   // (0,0) = degenerate/missing asset; shader no-ops
    var opacity: Float = 1.0
    var textureLayer: UInt32 = 0
}

/// GPU overlay parameters matching the Metal `MaskOverlayParams` struct.
struct MaskOverlayParams {
    var center: SIMD2<Float> = .zero
    var radii: SIMD2<Float> = .zero
    var rotation: Float = 0
    var feather: Float = 0
    var cornerRadius: Float = 1
    var inverted: Float = 0
    var visible: UInt32 = 0

    var scale: SIMD2<Float> = .zero
    var sourceSize: SIMD2<Float> = .zero
    var drawableSize: SIMD2<Float> = .zero

    var viewportOrigin: SIMD2<Float> = .zero
    var viewportSize: SIMD2<Float> = SIMD2<Float>(1, 1)
}

/// GPU HSL per-color channel parameters matching Metal `HSLChannelParams`.
struct HSLChannelParams {
    var saturation: Float = 0
    var luminance: Float = 0
    var hueShift: Float = 0
    var _pad: Float = 0
}

/// GPU HSL adjustment parameters matching Metal `HSLParams`.
struct HSLParams {
    var channels: (HSLChannelParams, HSLChannelParams, HSLChannelParams,
                   HSLChannelParams, HSLChannelParams, HSLChannelParams,
                   HSLChannelParams) = (
        HSLChannelParams(), HSLChannelParams(), HSLChannelParams(),
        HSLChannelParams(), HSLChannelParams(), HSLChannelParams(),
        HSLChannelParams()
    )
    var activeFlags: UInt32 = 0
    var _pad0: UInt32 = 0
    var _pad1: UInt32 = 0
    var _pad2: UInt32 = 0
}

/// Uniform buffer layout matching the Metal `EditParams` struct.
/// Contains all edit operations: tonal (via LUT), vibrance, saturation, density, white balance.
struct EditParams {
    var globalDensity: Float = 0
    var vibrance: Float = 0
    var saturation: Float = 1
    var gamutClipMode: UInt32 = 0

    var sharpness: Float = 0
    var clarity: Float = 0
    var dehaze: Float = 0
    var globalPositiveEV: Float = 0

    var whiteBalanceMatrix: simd_float3x3 = matrix_identity_float3x3

    var activeFlags: UInt32 = 0  // bit0=toneLUT, bit1=vibrance, bit2=saturation, bit3=whiteBalance, bit4=hdrMode, bit5=anonymizer, bit6=globalDensity, bit7=sourceHeadroom, bit8=sharpness, bit9=clarity, bit10=dehaze, bit11=highlightReconstruction
    var maskCount: UInt32 = 0

    var scale: SIMD2<Float> = .zero
    var sourceSize: SIMD2<Float> = .zero
    var drawableSize: SIMD2<Float> = .zero

    var viewportOrigin: SIMD2<Float> = .zero
    var viewportSize: SIMD2<Float> = SIMD2<Float>(1, 1)

    var lutDomainMin: Float = ToneCurveGenerator.domainMin
    var lutDomainMax: Float = ToneCurveGenerator.domainMax

    // Crop viewport (clean-feed only): rotate sampling around the crop center so the
    // feed shows the confirmed crop+straighten upright. (0.5,0.5)/0 = no rotation.
    var viewportCenter: SIMD2<Float> = SIMD2<Float>(0.5, 0.5)
    var viewportRotation: Float = 0
    var _padViewport: Float = 0

    // Half-extent of the crop rectangle as a fraction of the drawable, centered. Pixels
    // beyond this get the background color — the actual crop "cut" (the rest of the visible
    // region samples in-bounds image, so without this the crop edges wouldn't show).
    // (0.5, 0.5) = no crop mask (full drawable).
    var cropHalfExtent: SIMD2<Float> = SIMD2<Float>(0.5, 0.5)

    // Number of entries in the layer-order buffer (buffer index 3). Each entry is either
    // `globalOrderSentinel` (run the global adjustment block) or a mask index into the mask
    // buffer. Drives the per-pixel processing sequence so the global node can be reordered
    // among the masks. Always ≥ 1 (the global node is always present).
    var orderCount: UInt32 = 0
    var anonymizerAmount: Float = 0   // 0-1 global slider strength, gated by activeFlags bit5
    var anonymizerBlackOut: Float = 0 // 0 or 1

    var maskOverlayIndex: Int32 = -1  // mask buffer index to visualize, or -1 = none
    var maskOverlayOpacity: Float = 0 // 0-1 red-tint strength (matte mode replaces the image)

    var watermarkCount: UInt32 = 0    // number of active watermark layers (0-4)
    var watermarkFrame: UInt32 = 0    // 0 = source UV, 1 = crop-output UV
    var useNearestNeighbor: UInt32 = 0
    var maskOverlayMode: UInt32 = 0   // 0 = red coverage tint, 1 = black/white matte

    // Multi-pass execution. `orderOffset` selects the first entry in the shared layer-order
    // buffer for this dispatch; `orderCount` above is the number of entries in this pass.
    // executionFlags: bit0=intermediate (skip output transforms/overlays),
    // bit1=input texture is in drawable/output coordinates,
    // bit2=render in the full source frame (identity viewport).
    var orderOffset: UInt32 = 0
    var executionFlags: UInt32 = 0
    var _padExecution0: UInt32 = 0
    var _padExecution1: UInt32 = 0

    var filmGrain: Float = 0
    var filmHalation: Float = 0
    var filmBloom: Float = 0
    var filmVignette: Float = 0
    var filmEdgeBlur: Float = 0
    var filmGrainCoarseness: Float = 0
    var highlightReconstruction: Float = 0
    var _padFilm2: Float = 0
}

/// One compute segment in the compiled edit graph. Adjacent pointwise layers share a segment;
/// an Anonymizer node is isolated because it samples neighboring pixels from the fully-rendered
/// output of every upstream segment.
nonisolated struct EditRenderPass: Sendable, Equatable {
    var orderOffset: Int
    var orderCount: Int
    var requiresMipmappedInput: Bool
    /// The Redact Anonymizer chain this pass's anonymizer node samples (run on the pass's
    /// input before the edit kernel); nil when the pass has no layered anonymizer.
    var redact: RedactParameters? = nil
    /// Luminance range mask requiring a 2D separable Gaussian spatial feather matte on this
    /// pass's input before the edit kernel; nil when the pass has no spatial luminance feather.
    var luminanceFeather: LuminanceRangeMask? = nil
}

/// Pure layer-order compiler kept separate from Metal resource management so ordering behavior
/// can be unit-tested without a GPU. The encoded order grammar matches `uploadLayerOrder`.
nonisolated enum EditRenderPassPlanner {
    static let globalOrderSentinel: UInt32 = 0xFFFF_FFFF
    static let watermarkOrderFlag: UInt32 = 0x8000_0000

    static func makePlan(
        orderEntries: [UInt32],
        globalSpatialEffectsActive: Bool,
        anonymizerMaskIndices: Set<Int>,
        luminanceFeatherMasks: [Int: LuminanceRangeMask] = [:],
        globalRedact: RedactParameters? = nil,
        maskRedact: [Int: RedactParameters] = [:]
    ) -> [EditRenderPass] {
        guard !orderEntries.isEmpty else { return [] }

        func isSpatial(_ entry: UInt32) -> Bool {
            if entry == globalOrderSentinel {
                return globalSpatialEffectsActive
            }
            guard entry & watermarkOrderFlag == 0 else { return false }
            let idx = Int(entry)
            return anonymizerMaskIndices.contains(idx) || luminanceFeatherMasks[idx] != nil
        }

        var result: [EditRenderPass] = []
        var pointwiseStart = 0
        for (index, entry) in orderEntries.enumerated() where isSpatial(entry) {
            if pointwiseStart < index {
                result.append(EditRenderPass(
                    orderOffset: pointwiseStart,
                    orderCount: index - pointwiseStart,
                    requiresMipmappedInput: false
                ))
            }
            let maskIdx = (entry == globalOrderSentinel || entry & watermarkOrderFlag != 0) ? nil : Int(entry)
            let needsMips = entry == globalOrderSentinel
                || (maskIdx.map { anonymizerMaskIndices.contains($0) } ?? false)
            result.append(EditRenderPass(
                orderOffset: index,
                orderCount: 1,
                requiresMipmappedInput: needsMips,
                redact: entry == globalOrderSentinel ? globalRedact : maskIdx.flatMap { maskRedact[$0] },
                luminanceFeather: maskIdx.flatMap { luminanceFeatherMasks[$0] }
            ))
            pointwiseStart = index + 1
        }
        if pointwiseStart < orderEntries.count {
            result.append(EditRenderPass(
                orderOffset: pointwiseStart,
                orderCount: orderEntries.count - pointwiseStart,
                requiresMipmappedInput: false
            ))
        }
        return result
    }
}

/// Manages the Metal compute pipeline for real-time edit preview.
///
/// NSCache-compatible wrapper for an immutable, fully-populated Metal texture handle.
///
/// `MTLTexture` does not declare `Sendable`, so this wrapper supplies the audited unchecked
/// boundary. A texture enters the speculative cache only after its CI render and mip generation
/// have completed. Cache owners may retain, remove, and promote that handle, but never mutate its
/// contents while it is cached. The scalar white-balance values are immutable as well.
nonisolated final class MTLTextureWrapper: @unchecked Sendable {
    let texture: MTLTexture
    let neutralTemperature: Float
    let neutralTint: Float
    /// Orientation, decode size, and RAW decode profile baked into the pixels. A precached
    /// texture is promoted in place of the foreground decode only when all three match.
    let exifOrientation: Int
    let decodeMaxPixelSize: CGFloat?
    let rawDecodeProfile: RAWDecodeProfile?
    nonisolated init(
        _ texture: MTLTexture,
        neutralTemperature: Float = 6500,
        neutralTint: Float = 0,
        exifOrientation: Int = 1,
        decodeMaxPixelSize: CGFloat? = nil,
        rawDecodeProfile: RAWDecodeProfile? = nil
    ) {
        self.texture = texture
        self.neutralTemperature = neutralTemperature
        self.neutralTint = neutralTint
        self.exifOrientation = exifOrientation
        self.decodeMaxPixelSize = decodeMaxPixelSize
        self.rawDecodeProfile = rawDecodeProfile
    }
}

/// Serializes source-texture replacement against image-session invalidation.
///
/// A source upload performs expensive Core Image and Metal work off the main actor. Cancelling
/// its Swift task cannot stop a command buffer that has already been committed, so cooperative
/// cancellation alone is not enough: an obsolete upload could otherwise publish after the user
/// navigates away. The gate holds one generation lock across the final publication closure. A
/// session transition either runs before that closure and rejects it, or runs afterwards and
/// clears the just-published texture; stale pixels therefore cannot survive the transition.
nonisolated final class MetalSourcePublicationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var activeGeneration: UInt64?

    func beginSession(_ generation: UInt64, clearing: () -> Void) {
        lock.withLock {
            activeGeneration = generation
            clearing()
        }
    }

    /// Advances publication identity without clearing the last good texture. Used by an
    /// in-memory rotation, where the old texture remains a valid fallback until its replacement
    /// finishes but every upload started before the rotation must be rejected.
    func replaceGeneration(_ generation: UInt64) {
        lock.withLock { activeGeneration = generation }
    }

    @discardableResult
    func publishIfCurrent(
        sessionGeneration: UInt64,
        publication: () -> Void
    ) -> Bool {
        lock.withLock {
            guard activeGeneration == sessionGeneration else { return false }
            publication()
            return true
        }
    }

    func invalidate(clearing: () -> Void) {
        lock.withLock {
            activeGeneration = nil
            clearing()
        }
    }
}

/// Handles ALL edit operations via a unified shader: tonal adjustments through a 1D LUT
/// (Exposure, Contrast, Blacks, Shadows, Highlights, Whites), plus vibrance, saturation,
/// and white balance. The LUT is regenerated on every slider change (~microseconds).
final class MetalEditPipeline: @unchecked Sendable {

    /// A memory-pressure cancellation token for synchronous Metal precache uploads. Metal command
    /// buffers cannot be cancelled after commit, so the gate invalidates work at every safe
    /// boundary and, critically, prevents a completed buffer from repopulating the evicted cache.
    nonisolated private final class SpeculativePrecacheGate: @unchecked Sendable {
        private let lock = NSLock()
        private var generation: UInt64 = 0
        private var enabled = true

        func begin() -> UInt64? {
            lock.withLock { enabled ? generation : nil }
        }

        func isValid(_ permit: UInt64) -> Bool {
            lock.withLock { enabled && generation == permit }
        }

        /// Runs the final cache publication while holding the same generation lock used by
        /// memory-pressure cancellation. This closes the check-then-insert gap that could
        /// otherwise repopulate the cache immediately after an eviction.
        func commitIfValid(_ permit: UInt64, _ body: () -> Void) -> Bool {
            lock.withLock {
                guard enabled && generation == permit else { return false }
                body()
                return true
            }
        }

        func cancelAndSuppress() {
            lock.withLock {
                generation &+= 1
                enabled = false
            }
        }

        /// Rejects every in-flight permit without changing whether new work is allowed, e.g.
        /// when the RAW decode settings change under a precache that already started decoding.
        func invalidateInFlight() {
            lock.withLock { generation &+= 1 }
        }

        func resume() {
            lock.withLock {
                generation &+= 1
                enabled = true
            }
        }
    }

    /// Thread-safe lifetime owner for speculative textures and their memory-budget registration.
    /// All `NSCache` access, including limit changes from the memory-pressure callback and worker
    /// publication from adjacent-image precaching, passes through this lock. The registration is
    /// installed exactly once and retained for the same lifetime as the cache; releasing this
    /// holder releases the registration and unregisters the participant.
    nonisolated private final class SpeculativeTextureCacheState: @unchecked Sendable {
        private let lock = NSLock()
        private let cache = NSCache<NSURL, MTLTextureWrapper>()
        private var memoryRegistration: ImageMemoryCoordinator.Registration?
        private var criticalPressureRegistration: ImageMemoryCoordinator.Registration?

        init(countLimit: Int) {
            cache.countLimit = countLimit
        }

        func installMemoryRegistration(_ registration: ImageMemoryCoordinator.Registration) {
            lock.withLock {
                precondition(memoryRegistration == nil, "Image-memory registration may only be installed once")
                memoryRegistration = registration
            }
        }

        func installCriticalPressureRegistration(_ registration: ImageMemoryCoordinator.Registration) {
            lock.withLock {
                precondition(criticalPressureRegistration == nil, "Critical pressure registration may only be installed once")
                criticalPressureRegistration = registration
            }
        }

        func setTotalCostLimit(_ limit: Int) {
            lock.withLock { cache.totalCostLimit = limit }
        }

        func configure(countLimit: Int, totalCostLimit: Int) {
            lock.withLock {
                cache.countLimit = countLimit
                cache.totalCostLimit = totalCostLimit
            }
        }

        func removeAll() {
            lock.withLock { cache.removeAllObjects() }
        }

        func remove(for url: URL) {
            lock.withLock { cache.removeObject(forKey: url as NSURL) }
        }

        func insert(_ wrapper: MTLTextureWrapper, for url: URL, cost: Int) {
            lock.withLock {
                cache.setObject(wrapper, forKey: url as NSURL, cost: cost)
            }
        }

        func contains(
            url: URL,
            exifOrientation: Int,
            decodeMaxPixelSize: CGFloat?,
            rawDecodeProfile: RAWDecodeProfile? = nil
        ) -> Bool {
            lock.withLock {
                guard let wrapper = cache.object(forKey: url as NSURL) else { return false }
                return wrapper.exifOrientation == exifOrientation
                    && wrapper.decodeMaxPixelSize == decodeMaxPixelSize
                    && wrapper.rawDecodeProfile == rawDecodeProfile
            }
        }

        func take(for url: URL) -> MTLTextureWrapper? {
            lock.withLock {
                let key = url as NSURL
                guard let wrapper = cache.object(forKey: key) else { return nil }
                cache.removeObject(forKey: key)
                return wrapper
            }
        }
    }

    /// Immutable identity wrapper for non-Sendable Metal protocol values. The wrapper makes only
    /// the handle binding Sendable; resource contents still require the pipeline's executor.
    nonisolated private struct StableMetalHandle<Resource>: @unchecked Sendable {
        let resource: Resource
    }

    /// 3-slot ring buffer for the 1D tone LUT texture so 120 Hz slider drags write into an
    /// inactive slot and publish atomically instead of mutating a `.shared` texture while the
    /// GPU preview or scope pass is still sampling it.
    nonisolated private final class LUTTextureRingBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private let slots: [MTLTexture]
        private var activeIndex: Int = 0

        init(slots: [MTLTexture]) {
            precondition(!slots.isEmpty)
            self.slots = slots
        }

        var activeTexture: MTLTexture {
            lock.withLock { slots[activeIndex] }
        }

        func nextWritableSlot() -> (index: Int, texture: MTLTexture) {
            lock.withLock {
                let next = (activeIndex + 1) % slots.count
                return (next, slots[next])
            }
        }

        func publish(slotIndex: Int) {
            lock.withLock {
                activeIndex = slotIndex
            }
        }
    }

    /// Lock-backed publication boundary for source pixels. Source decode/upload may finish on a
    /// worker while the main-thread preview reads the last completed texture. Keeping the pair in
    /// one storage object makes it impossible to publish the texture and its baked orientation
    /// through unrelated unsafe isolation escapes.
    nonisolated private final class SourceState: @unchecked Sendable {
        private let lock = NSLock()
        private var texture: MTLTexture?
        private var orientation = 1
        private var revision: UInt64 = 0

        func snapshot() -> (texture: MTLTexture?, orientation: Int) {
            lock.withLock { (texture, orientation) }
        }

        /// Advances on every publication (upload, precache promotion, clear), so observers that
        /// cannot observe the texture itself can tell that the source changed.
        var currentRevision: UInt64 {
            lock.withLock { revision }
        }

        func publish(texture: MTLTexture?, orientation: Int? = nil) {
            lock.withLock {
                self.texture = texture
                if let orientation {
                    self.orientation = orientation
                }
                revision &+= 1
            }
        }
    }

    /// Lock-backed weak mirror reference. The mirror is installed by the main-thread facade but
    /// source uploads are deliberately worker-safe and need a race-free snapshot for publication.
    nonisolated private final class MirrorState: @unchecked Sendable {
        private let lock = NSLock()
        private weak var value: MetalEditPipeline?

        func get() -> MetalEditPipeline? {
            lock.withLock { value }
        }

        func set(_ value: MetalEditPipeline?) {
            lock.withLock { self.value = value }
        }
    }

    /// White-balance references are owner-written and may be read by the detached eyedropper
    /// solver. The pair is snapshotted atomically so one matrix cannot mix two reference updates.
    nonisolated private final class WhiteBalanceReference: @unchecked Sendable {
        private let lock = NSLock()
        private var temperature = 6500.0
        private var tint = 0.0

        func snapshot() -> (temperature: Double, tint: Double) {
            lock.withLock { (temperature, tint) }
        }

        func setTemperature(_ value: Double) {
            lock.withLock { temperature = value }
        }

        func setTint(_ value: Double) {
            lock.withLock { tint = value }
        }
    }

    /// Mutable compiled render-plan storage. This object does not synchronize itself: every
    /// access passes through the executor-checked pipeline wrappers below.
    nonisolated private final class ExecutorOwnedRenderPassState: @unchecked Sendable {
        struct Snapshot {
            var plan: [EditRenderPass] = []
            var orderEntries: [UInt32] = []
            var overlayLuminanceFeather: LuminanceRangeMask? = nil
        }

        private var state = Snapshot()

        func replace(
            with plan: [EditRenderPass],
            orderEntries: [UInt32] = [],
            overlayLuminanceFeather: LuminanceRangeMask? = nil
        ) {
            state = Snapshot(
                plan: plan,
                orderEntries: orderEntries,
                overlayLuminanceFeather: overlayLuminanceFeather
            )
        }

        func snapshot() -> [EditRenderPass] {
            state.plan
        }

        func fullSnapshot() -> Snapshot {
            state
        }
    }

    /// One coherent viewport snapshot. The five values are consumed together by the edit and
    /// overlay shaders, so publishing them as a single value prevents a render from combining
    /// fields from different zoom/pan or crop updates.
    nonisolated private struct ViewportStateSnapshot: Sendable {
        var origin: SIMD2<Float> = .zero
        var size = SIMD2<Float>(1, 1)
        var center = SIMD2<Float>(0.5, 0.5)
        var rotation: Float = 0
        var cropHalfExtent = SIMD2<Float>(0.5, 0.5)
    }

    /// Mutable viewport storage owned by the pipeline's selected state executor. Like the
    /// compiled render plan above, synchronization is enforced by the checked wrappers below.
    nonisolated private final class ExecutorOwnedViewportState: @unchecked Sendable {
        private var value = ViewportStateSnapshot()

        func replace(with value: ViewportStateSnapshot) {
            self.value = value
        }

        func snapshot() -> ViewportStateSnapshot {
            value
        }
    }

    /// CPU-only caches and conversion scratch reused by the render path. This storage is not
    /// internally synchronized: its invariant is stronger and cheaper — every access must pass
    /// through `withExecutorOwnedCacheState`, which enforces the pipeline's selected serial state
    /// executor before exposing inout value storage to a synchronous closure. No reference to
    /// this holder can escape that closure.
    nonisolated private final class ExecutorOwnedCacheState: @unchecked Sendable {
        struct Storage {
            var float16Buffer: [UInt16]
            var lutInterleaveBuffer: [Float]
            var lastBuiltColorLUTData: [Data?]
            var parsedColorLUTs: [ParsedCubeLUT?]
            /// Parsed + resampled LUTs keyed by their file bytes, so a LUT whose slot shifts
            /// (an earlier layer deleted, muted, or reordered) is re-uploaded, not re-parsed.
            /// Pruned to the LUTs in use after every refresh.
            var colorLUTsByData: [Data: (parsed: ParsedCubeLUT, halfSlices: [[UInt16]])] = [:]
            var cachedWBKey: (Double, Double, Double, Double)?
            var cachedWBMatrix: simd_float3x3?
        }

        private var storage: Storage

        init(lutEntryCount: Int, colorLUTSlotCount: Int) {
            storage = Storage(
                float16Buffer: [UInt16](repeating: 0, count: lutEntryCount * 4),
                lutInterleaveBuffer: [Float](repeating: 0, count: lutEntryCount * 4),
                lastBuiltColorLUTData: Array(repeating: nil, count: colorLUTSlotCount),
                parsedColorLUTs: Array(repeating: nil, count: colorLUTSlotCount)
            )
        }

        func withMutableStorage<Result>(
            _ body: (inout Storage) throws -> Result
        ) rethrows -> Result {
            try body(&storage)
        }
    }

    /// Live preview choices consumed together by one parameter upload. This value is owned by
    /// the pipeline's selected serial state executor; taking one snapshot at the start of
    /// `updateParams` prevents a render generation from mixing a new gamut mode or mask target
    /// with an older redraw callback.
    nonisolated private struct LiveStateSnapshot {
        var gamutClipMode: UInt32 = 0
        var maskOverlayMaskID: UUID?
        var maskMattePreviewMaskID: UUID?
        /// 0 = auto red tint (unadjusted only), 1 = persistent B&W matte, 2 = persistent red tint
        var maskOverlayModeOverride: UInt32 = 0
        var onParamsChanged: (() -> Void)?
        var lastLoggedDrawableWidth = 0
        /// While set, the Clean Feed mirror keeps these settings instead of following every
        /// `updateParams` (see `holdMirrorParams(_:)`).
        var heldMirrorSettings: HeldMirrorSettings?
    }

    /// Settings the Clean Feed mirror is pinned to. A box so "held at no settings" differs from
    /// "not held".
    nonisolated struct HeldMirrorSettings {
        let settings: CameraRawSettings?
    }

    /// Mutable live-preview storage with no internal synchronization. All access is routed
    /// through the checked pipeline wrappers below, so the holder and its mutable storage remain
    /// confined to the selected serial state executor.
    nonisolated private final class ExecutorOwnedLiveState: @unchecked Sendable {
        private var value = LiveStateSnapshot()

        func snapshot() -> LiveStateSnapshot {
            value
        }

        func update<Result>(_ body: (inout LiveStateSnapshot) -> Result) -> Result {
            body(&value)
        }
    }

    /// Watermark texture identity, its decode cache, and the frame geometry used to size active
    /// layers form one render generation. The holder is intentionally unsynchronized: every
    /// access passes through the executor-checked pipeline accessors below, keeping live preview
    /// on the main thread and export state on the dedicated offscreen render queue.
    nonisolated private final class ExecutorOwnedWatermarkState: @unchecked Sendable {
        struct Storage {
            var texture: MTLTexture?
            var lastBuiltAssetIDs: [UUID] = []
            var lastBuiltLibraryRevision = -1
            var lastBuiltAspects: [UUID: (slice: Int, aspect: Double)] = [:]
            var lastFailedAssetIDs: [UUID] = []
            var lastFailedLibraryRevision = -1
            var failedRetryAfter: ContinuousClock.Instant?
            /// `WatermarkDecodedImageCache.generation` when the partial build was memoized; a
            /// background PNG load finishing since invalidates the cooldown.
            var lastFailedCacheGeneration = -1
            var activeDisplayLayers: [WatermarkLayer] = []
            var frame: UInt32 = 0
            var imageSize = MTLSize(width: 0, height: 0, depth: 0)
        }

        private var storage = Storage()

        func snapshot() -> Storage {
            storage
        }

        func update(_ body: (inout Storage) -> Void) {
            body(&storage)
        }
    }

    /// Brush raster textures and the cache key describing their contents form one render
    /// generation. This holder is intentionally unsynchronized: all access goes through the
    /// executor-checked synchronous wrappers below, keeping preview state on the main thread and
    /// export state on the dedicated offscreen render queue.
    nonisolated private final class ExecutorOwnedBrushRasterState: @unchecked Sendable {
        struct Storage {
            var envelopeScratch: MTLTexture?
            var liveStrokeBase: MTLTexture?
            var liveStrokeLayer: Int?
            var liveStrokeLastDab: BrushDab?
            var liveStrokeUsesOdds: Bool?
            var alphaTexture: MTLTexture?
            var lastBuiltSources: [MaskAlphaSource] = []
            var lastBuiltSize = MTLSize(width: 0, height: 0, depth: 0)
        }

        private var storage = Storage()

        func snapshot() -> Storage {
            storage
        }

        func update(_ body: (inout Storage) -> Void) {
            body(&storage)
        }
    }

    /// Identity of a decoded AI-matte source texture: the persisted PNG bytes only. Levels and
    /// blur are applied per rebuild on the GPU (`encodeRefinedAIMask`) and orientation by the
    /// blit, so neither is part of the key — dragging a refine slider never re-decodes the PNG.
    nonisolated private struct AIMaskTextureKey: Equatable {
        let pngData: Data

        init(_ mask: AIMaskGeometry) {
            pngData = mask.pngData
        }
    }

    /// Per-frame render-graph intermediates and decoded AI-matte textures. Unsynchronized like
    /// the other executor-owned holders: every access goes through the executor-checked
    /// wrappers below. Ping/pong are reused only by the live `render(to:)` path, whose command
    /// buffers all go to this engine's single queue, so Metal's hazard tracking orders a
    /// frame's writes after the previous frame's reads of the same texture.
    nonisolated private final class ExecutorOwnedRenderScratchState: @unchecked Sendable {
        struct Storage {
            var ping: MTLTexture?
            var pong: MTLTexture?
            var comparisonSnapshot: MTLTexture?
            var redactA: MTLTexture?
            var redactB: MTLTexture?
            var redactOut: MTLTexture?
            /// Reduced copies for wide blurs (`RedactStage.maximumDirectBlurRadius`).
            var redactReducedA: MTLTexture?
            var redactReducedB: MTLTexture?
            /// Adaptive-resolution separable 2D Gaussian scratch pair (R16Float) for luminance feather.
            var lumMatteA: MTLTexture?
            var lumMatteB: MTLTexture?
            /// Preserved or on-demand feathered luminance matte for the selected mask overlay.
            var lumMatteOverlay: MTLTexture?
            var intermediateAllocationCount = 0
            var aiMaskTextures: [(key: AIMaskTextureKey, texture: MTLTexture)] = []
            var aiMaskTextureDecodeCount = 0
        }

        private var storage = Storage()

        func snapshot() -> Storage {
            storage
        }

        func update<Result>(_ body: (inout Storage) -> Result) -> Result {
            body(&storage)
        }
    }

    /// Owns mutable render-state buffers and caches. Live preview / Clean Feed instances are
    /// main-thread-owned; the singleton export instance is owned by `offscreenRenderQueue`.
    /// Source upload and adjacent-image precaching are deliberate worker-safe exceptions: they
    /// publish through lock-backed source and speculative-cache holders.
    nonisolated private enum StateExecutor {
        case mainThread
        case offscreenRenderQueue(DispatchQueue)
    }

    private let stateExecutor: StateExecutor

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    /// Source upload and adjacent-image precache each get their own queue: the first render of
    /// a RAW runs Core Image's lazy demosaic, and on the live queue it would hold the first
    /// slider frames after navigation behind a neighbour's decode. Both paths wait for their
    /// command buffers (render, then mips) before publishing the texture, so readers on the
    /// live queue never need cross-queue synchronization.
    private let sourceUploadQueue: MTLCommandQueue
    private let precacheQueue: MTLCommandQueue
    private let pipelineState: MTLComputePipelineState
    /// Redact Anonymizer layer passes (RedactAnonymizer.metal), in `RedactKernel` order. Empty
    /// when the shaders are missing; an anonymizer render then fails closed.
    private let redactPipelineStates: [MTLComputePipelineState]

    private let sourceState = SourceState()
    private let sourcePublicationGate = MetalSourcePublicationGate()
    /// EXIF orientation baked into the source texture's pixels. Mask geometry
    /// arrives in the sensor (XMP) frame, so `updateParams` uses this to
    /// transform masks into the texture's display frame. Guarded by
    /// `sourceTextureLock` like the texture it describes.
    nonisolated var sourceTexture: MTLTexture? {
        sourceState.snapshot().texture
    }

    nonisolated var sourceOrientation: Int {
        sourceState.snapshot().orientation
    }

    nonisolated private func setSourceTexture(_ value: MTLTexture?) {
        sourceState.publish(texture: value)
    }

    nonisolated private func setSourceTexture(_ value: MTLTexture?, orientation: Int) {
        sourceState.publish(texture: value, orientation: orientation)
    }
    /// Pre-cached Metal textures for adjacent images (prev/next), keyed by URL. The lock-backed
    /// holder is shared by worker precaching and memory-pressure callbacks. It starts with a
    /// two-item ceiling; adaptive byte limits may reduce that further for large sources.
    private let speculativeTextureCacheState = SpeculativeTextureCacheState(countLimit: 2)
    private let imageMemoryCoordinator: ImageMemoryCoordinator
    private let speculativePrecacheGate = SpeculativePrecacheGate()
    /// Stable resource handles. The references never change after construction; mutations of
    /// shared buffer contents remain confined to state-executor-checked entry points. Main-actor
    /// computed properties expose the subset consumed by the live scope view.
    nonisolated private let paramsBufferHandle: StableMetalHandle<MTLBuffer?>
    nonisolated private let lutTextureRing: LUTTextureRingBuffer
    nonisolated private let identityLutTextureHandle: StableMetalHandle<MTLTexture>
    nonisolated private let maskBufferHandle: StableMetalHandle<MTLBuffer?>
    nonisolated private let hslBufferHandle: StableMetalHandle<MTLBuffer?>
    var paramsBuffer: MTLBuffer? { paramsBufferHandle.resource }
    var lutTexture: MTLTexture { lutTextureRing.activeTexture }
    var maskBuffer: MTLBuffer? { maskBufferHandle.resource }
    var hslBuffer: MTLBuffer? { hslBufferHandle.resource }
    /// Layer-processing order (buffer index 3): a sequence of `orderCount` UInt32 entries,
    /// each either `globalOrderSentinel` or a mask index into `maskBuffer`. Populated by
    /// `updateParams` from `CameraRawSettings.resolvedLayerOrder()`.
    nonisolated private let orderBufferHandle: StableMetalHandle<MTLBuffer?>
    var orderBuffer: MTLBuffer? { orderBufferHandle.resource }
    /// Compiled compute segments for the currently uploaded order. A single entry retains the
    /// historical one-dispatch fast path; two or more entries use ping-pong intermediate
    /// textures so each spatial node samples the complete upstream composite.
    private let renderPassState = ExecutorOwnedRenderPassState()

    nonisolated private func replaceRenderPassPlan(
        with plan: [EditRenderPass],
        orderEntries: [UInt32] = [],
        overlayLuminanceFeather: LuminanceRangeMask? = nil
    ) {
        preconditionOnStateExecutor()
        renderPassState.replace(
            with: plan,
            orderEntries: orderEntries,
            overlayLuminanceFeather: overlayLuminanceFeather
        )
    }

    nonisolated private func renderPassPlanSnapshot() -> [EditRenderPass] {
        preconditionOnStateExecutor()
        return renderPassState.snapshot()
    }

    nonisolated private func renderPassStateSnapshot() -> ExecutorOwnedRenderPassState.Snapshot {
        preconditionOnStateExecutor()
        return renderPassState.fullSnapshot()
    }

    private let viewportState = ExecutorOwnedViewportState()

    nonisolated private func replaceViewportState(with value: ViewportStateSnapshot) {
        preconditionOnStateExecutor()
        viewportState.replace(with: value)
    }

    nonisolated private func viewportStateSnapshot() -> ViewportStateSnapshot {
        preconditionOnStateExecutor()
        return viewportState.snapshot()
    }

    private let executorOwnedCacheState = ExecutorOwnedCacheState(
        lutEntryCount: ToneCurveGenerator.lutSize,
        colorLUTSlotCount: maxColorLUTs
    )

    /// The sole access boundary for `ExecutorOwnedCacheState`; keeping the closure synchronous
    /// prevents the mutable reference from surviving beyond the checked executor scope.
    nonisolated private func withExecutorOwnedCacheState<Result>(
        _ body: (inout ExecutorOwnedCacheState.Storage) throws -> Result
    ) rethrows -> Result {
        preconditionOnStateExecutor()
        return try executorOwnedCacheState.withMutableStorage(body)
    }

    private let executorOwnedLiveState = ExecutorOwnedLiveState()

    nonisolated private func liveStateSnapshot() -> LiveStateSnapshot {
        preconditionOnStateExecutor()
        return executorOwnedLiveState.snapshot()
    }

    @discardableResult
    nonisolated private func updateLiveState<Result>(
        _ body: (inout LiveStateSnapshot) -> Result
    ) -> Result {
        preconditionOnStateExecutor()
        return executorOwnedLiveState.update(body)
    }

    private let executorOwnedWatermarkState = ExecutorOwnedWatermarkState()

    nonisolated private func watermarkStateSnapshot() -> ExecutorOwnedWatermarkState.Storage {
        preconditionOnStateExecutor()
        return executorOwnedWatermarkState.snapshot()
    }

    nonisolated private func updateWatermarkState(
        _ body: (inout ExecutorOwnedWatermarkState.Storage) -> Void
    ) {
        preconditionOnStateExecutor()
        executorOwnedWatermarkState.update(body)
    }

    private let executorOwnedBrushRasterState = ExecutorOwnedBrushRasterState()

    nonisolated private func brushRasterStateSnapshot() -> ExecutorOwnedBrushRasterState.Storage {
        preconditionOnStateExecutor()
        return executorOwnedBrushRasterState.snapshot()
    }

    nonisolated private func updateBrushRasterState(
        _ body: (inout ExecutorOwnedBrushRasterState.Storage) -> Void
    ) {
        preconditionOnStateExecutor()
        executorOwnedBrushRasterState.update(body)
    }

    private let executorOwnedRenderScratchState = ExecutorOwnedRenderScratchState()

    @discardableResult
    nonisolated private func updateRenderScratchState<Result>(
        _ body: (inout ExecutorOwnedRenderScratchState.Storage) -> Result
    ) -> Result {
        preconditionOnStateExecutor()
        return executorOwnedRenderScratchState.update(body)
    }

    /// Test seam: how many render-graph intermediates this engine has allocated.
    nonisolated var renderGraphIntermediateAllocationCount: Int {
        preconditionOnStateExecutor()
        return executorOwnedRenderScratchState.snapshot().intermediateAllocationCount
    }

    /// Test seam: how many AI-matte PNGs this engine has decoded into textures.
    nonisolated var aiMaskTextureDecodeCount: Int {
        preconditionOnStateExecutor()
        return executorOwnedRenderScratchState.snapshot().aiMaskTextureDecodeCount
    }

    /// Releases the cached ping/pong intermediates (single-pass plan).
    /// Frees the multi-pass ping/pong textures. Redact scratch is kept while the pass still
    /// redacts: the single-pass path reuses it every frame, and reallocating up to three
    /// full-source rgba16Float textures per slider tick churns hundreds of MB.
    nonisolated private func releaseRenderGraphIntermediates(
        keepingRedactScratch: Bool,
        keepingLuminanceScratch: Bool = false
    ) {
        updateRenderScratchState {
            $0.ping = nil
            $0.pong = nil
            if !keepingRedactScratch {
                $0.redactA = nil
                $0.redactB = nil
                $0.redactOut = nil
                $0.redactReducedA = nil
                $0.redactReducedB = nil
            }
            if !keepingLuminanceScratch {
                $0.lumMatteA = nil
                $0.lumMatteB = nil
                $0.lumMatteOverlay = nil
            }
        }
    }

    /// Releases every image-scoped scratch resource: ping/pong and decoded AI mattes. Called when
    /// the source image session begins or the source texture is cleared.
    nonisolated private func releaseImageScopedScratch() {
        updateRenderScratchState {
            $0.ping = nil
            $0.pong = nil
            $0.comparisonSnapshot = nil
            $0.redactA = nil
            $0.redactB = nil
            $0.redactOut = nil
            $0.redactReducedA = nil
            $0.redactReducedB = nil
            $0.lumMatteA = nil
            $0.lumMatteB = nil
            $0.lumMatteOverlay = nil
            $0.aiMaskTextures = []
        }
    }

    /// Releases the full-resolution per-render GPU resources of the process-lifetime offscreen
    /// engine: raster-mask alpha array + envelope scratch, decoded AI mattes and render-graph
    /// intermediates. Without this the singleton kept the last render's textures alive for the
    /// rest of the session (up to ~0.8 GB after a 45 MP render with 8 masks). Every offscreen
    /// render rebuilds these from settings anyway, so the per-render cost is a texture allocation.
    /// The cache key is reset with the textures so no later render mistakes "nil" for "current".
    ///
    /// The watermark texture array is deliberately kept: it is small (a few MB, keyed by asset
    /// IDs + library revision) and this engine also renders edited thumbnails and full-screen
    /// previews, so dropping it re-read (a coordinated iCloud read) and re-decoded the PNG on
    /// every one of them. It is released on memory pressure (`releaseCachedWatermarkTexture`).
    nonisolated private func releaseTransientRenderResources() {
        updateBrushRasterState { $0 = ExecutorOwnedBrushRasterState.Storage() }
        releaseImageScopedScratch()
    }

    /// Drops the cached watermark texture array (memory pressure); the next render reloads it.
    nonisolated func releaseCachedWatermarkTexture() {
        preconditionOnStateExecutor()
        updateWatermarkState {
            $0.texture = nil
            $0.lastBuiltAssetIDs = []
            $0.lastBuiltLibraryRevision = -1
            $0.lastBuiltAspects = [:]
            $0.lastFailedAssetIDs = []
            $0.lastFailedLibraryRevision = -1
            $0.failedRetryAfter = nil
            $0.lastFailedCacheGeneration = -1
        }
        WatermarkDecodedImageCache.shared.removeAll()
    }

    nonisolated var hasCachedWatermarkTexture: Bool {
        preconditionOnStateExecutor()
        return watermarkStateSnapshot().texture != nil
    }

    /// Frees Core Image's cached programs/intermediates for this engine's contexts.
    nonisolated func clearCoreImageCaches() {
        ciContext.clearCaches()
        auxiliaryCIContexts.clearCaches()
    }

    /// Test seam: number of per-render GPU textures (mask alpha, envelope scratch, AI mattes,
    /// ping/pong) this engine currently retains. The watermark cache is reported separately.
    nonisolated var retainedTransientRenderTextureCount: Int {
        preconditionOnStateExecutor()
        let raster = brushRasterStateSnapshot()
        let scratch = executorOwnedRenderScratchState.snapshot()
        let singles: [MTLTexture?] = [
            raster.alphaTexture, raster.envelopeScratch, scratch.ping, scratch.pong,
            scratch.lumMatteA, scratch.lumMatteB, scratch.lumMatteOverlay,
        ]
        return singles.compactMap { $0 }.count + scratch.aiMaskTextures.count
    }

    /// Test seam: transient textures retained by the shared offscreen (export) engine.
    nonisolated static func offscreenRetainedTransientTextureCountForTesting() -> Int {
        offscreenRenderer.retainedTransientTextureCount()
    }

    /// Test seam: whether the shared offscreen engine currently caches a watermark texture.
    nonisolated static func offscreenHasCachedWatermarkTextureForTesting() -> Bool {
        offscreenRenderer.hasCachedWatermarkTexture()
    }

    /// Runs the offscreen engine's memory-pressure eviction synchronously (tests).
    nonisolated static func evictOffscreenCachesForTesting() {
        offscreenRenderer.evictForMemoryPressure()
    }

    /// Test seam: number of decoded AI mattes currently retained by this engine.
    nonisolated var cachedAIMaskTextureCount: Int {
        preconditionOnStateExecutor()
        return executorOwnedRenderScratchState.snapshot().aiMaskTextures.count
    }

    /// Only the long-lived live-preview engines cache AI mattes across rebuilds. The shared
    /// offscreen/export engine decodes per render, as before, so a finished export does not keep
    /// its mattes alive.
    nonisolated private var cachesAIMaskTextures: Bool {
        if case .mainThread = stateExecutor { return true }
        return false
    }

    /// Gamut clipping mode for soft proof preview. 0=off, 1=sRGB, 2=P3, 3=Rec.2020.
    nonisolated var gamutClipMode: UInt32 {
        get { liveStateSnapshot().gamutClipMode }
        set {
            updateLiveState { $0.gamutClipMode = newValue }
            mirror?.gamutClipMode = newValue
        }
    }

    /// When set, `updateParams` red-tints this mask's coverage (ACR-style) so a freshly painted
    /// brush mask is visible before any adjustment. The kernel auto-hides it once the mask gains
    /// an adjustment. Set by the editor from selection / paint-mode state.
    nonisolated var maskOverlayMaskID: UUID? {
        get { liveStateSnapshot().maskOverlayMaskID }
        set { updateLiveState { $0.maskOverlayMaskID = newValue } }
    }

    /// When set, the selected mask replaces the editor image with a black/white coverage matte.
    /// This is intentionally not mirrored to the clean-feed pipeline: it is a transient editor
    /// hover aid rather than part of the rendered develop state.
    nonisolated var maskMattePreviewMaskID: UUID? {
        get { liveStateSnapshot().maskMattePreviewMaskID }
        set { updateLiveState { $0.maskMattePreviewMaskID = newValue } }
    }

    /// Persistent mask overlay visualization mode toggled by the user (`O` key / button):
    /// 0 = auto (red tint only when unadjusted), 1 = persistent B&W matte, 2 = persistent red tint.
    nonisolated var maskOverlayModeOverride: UInt32 {
        get { liveStateSnapshot().maskOverlayModeOverride }
        set { updateLiveState { $0.maskOverlayModeOverride = newValue } }
    }

    /// As-shot white balance from the RAW decoder. Used as the reference point for WB
    /// adjustments so that "Custom at as-shot temperature" produces an identity matrix.
    /// Writes belong to the render-state owner; locked reads allow the deliberately detached
    /// eyedropper solver to take a race-free reference snapshot.
    private let whiteBalanceReference = WhiteBalanceReference()
    nonisolated var asShotTemperature: Double {
        get { whiteBalanceReference.snapshot().temperature }
        set {
            preconditionOnStateExecutor()
            whiteBalanceReference.setTemperature(newValue)
            mirror?.asShotTemperature = newValue
        }
    }
    nonisolated var asShotTint: Double {
        get { whiteBalanceReference.snapshot().tint }
        set {
            preconditionOnStateExecutor()
            whiteBalanceReference.setTint(newValue)
            mirror?.asShotTint = newValue
        }
    }

    // MARK: - Clean-feed mirror

    /// Optional secondary pipeline (the clean-feed window on a second display) that
    /// mirrors this pipeline's **source texture** (shared by reference — no extra GPU
    /// memory) and **edit parameters**, so the second screen tracks the live edit.
    ///
    /// Only source + params + white-balance reference + gamut-clip mode are forwarded.
    /// Viewport and mask overlays are deliberately NOT forwarded: the mirror keeps its
    /// own viewport (letterboxed for the secondary display's aspect ratio) and a clean
    /// feed never shows mask-editing overlays. Setting/clearing happens on the main
    /// thread from the edit workspace; the weak reference avoids a retain cycle.
    private let mirrorState = MirrorState()
    nonisolated var mirror: MetalEditPipeline? {
        get { mirrorState.get() }
        set {
            preconditionOnStateExecutor()
            mirrorState.set(newValue)
        }
    }

    /// Pins the Clean Feed mirror to `settings`: later `updateParams` calls (a press-and-hold
    /// Before / mute projection of a photo with Anonymizer masks) still drive this editor, but
    /// the mirror keeps the redacted render so the audience display never shows the unblurred
    /// faces the editor is comparing against. Pushes `settings` to the mirror immediately.
    nonisolated func holdMirrorParams(_ settings: CameraRawSettings?) {
        updateLiveState { $0.heldMirrorSettings = HeldMirrorSettings(settings: settings) }
        mirror?.updateParams(settings)
        liveStateSnapshot().onParamsChanged?()
    }

    /// Resumes mirroring every `updateParams`. The caller's next `updateParams` re-syncs the
    /// mirror with the editor.
    nonisolated func releaseMirrorParams() {
        updateLiveState { $0.heldMirrorSettings = nil }
    }

    nonisolated var isHoldingMirrorParams: Bool {
        liveStateSnapshot().heldMirrorSettings != nil
    }

    /// Invoked at the end of every `updateParams` so the mirror's view can request a
    /// redraw. Called on whichever thread `updateParams` runs on — the live edit call
    /// sites are all on the main thread, matching the existing coordinator-redraw model.
    nonisolated var onParamsChanged: (() -> Void)? {
        get { liveStateSnapshot().onParamsChanged }
        set { updateLiveState { $0.onParamsChanged = newValue } }
    }

    nonisolated private static let maxMasks = DevelopLayerLimits.maxEnabledMasks
    /// One extra slot beyond `maxMasks` holds a hovered/overlaid muted mask without evicting
    /// the 16th enabled mask (e.g. an Anonymizer redaction mask). 17 × 120 B = 2040 B <= 4096 B.
    nonisolated private static let maxMaskBufferSlots = maxMasks + 1
    /// Max simultaneous 3D color LUT slots packed into the shared 2D-array texture. Decoupled
    /// from `maxMasks` so raising the mask limit to 16 doesn't double unused LUT VRAM.
    nonisolated static let maxColorLUTs = 4
    /// Every imported cube is CPU-resampled to this dimension, then packed into 33 consecutive
    /// slices of one 2D-array texture. This supports several independently ordered LUT nodes
    /// without declaring a variable number of Metal texture arguments.
    nonisolated static let colorLUTSize = 33
    /// Max simultaneous watermark layers (and, since each references one library asset,
    /// also the texture array's slice cap — fewer if several layers share one asset).
    nonisolated private static let maxWatermarks = DevelopLayerLimits.maxEnabledWatermarks
    /// Max layer-order entries: every mask, every watermark layer, plus the single global node.
    nonisolated static let maxOrderEntries = maxMasks + maxWatermarks + 1
    /// Order-buffer entry meaning "run the global adjustment block here".
    nonisolated private static let globalOrderSentinel =
        EditRenderPassPlanner.globalOrderSentinel
    /// Order-buffer high bit meaning "the low 31 bits are a watermark-layer index", so a
    /// watermark entry and the global sentinel (which also has this bit set) stay
    /// distinguishable from a plain mask index (always < maxMasks). See EditAdjustments.metal.
    nonisolated private static let watermarkOrderFlag =
        EditRenderPassPlanner.watermarkOrderFlag
    nonisolated private static let executionIntermediate: UInt32 = 1 << 0
    nonisolated private static let executionInputInDrawableFrame: UInt32 = 1 << 1
    nonisolated private static let executionIdentitySourceFrame: UInt32 = 1 << 2
    nonisolated private static let executionHasOverlayLumMatte: UInt32 = 1 << 3
    nonisolated private static let executionOverlayLumMatteInDrawableFrame: UInt32 = 1 << 4

    // Brush-mask rasterization (Phase 2). Optional — graceful degradation if the shaders are
    // missing.
    private let stampBrushPipelineState: MTLComputePipelineState?
    private let clearBrushAlphaPipelineState: MTLComputePipelineState?
    private let clearBrushRegionPipelineState: MTLComputePipelineState?
    private let compositeBrushPipelineState: MTLComputePipelineState?
    private let compositeBrushFromBasePipelineState: MTLComputePipelineState?
    private let blitRasterMaskPipelineState: MTLComputePipelineState?
    private let buildLuminanceMattePipelineState: MTLComputePipelineState?
    private let blurLuminanceMatte1DPipelineState: MTLComputePipelineState?
    /// Single-slice scratch texture holding one stroke's coverage envelope during a rebuild:
    /// dabs are max-stamped here, then source-over composited into `brushAlphaTexture` so
    /// separate strokes accumulate. Lazily sized to match the alpha array.
    nonisolated private var brushEnvScratch: MTLTexture? {
        get { brushRasterStateSnapshot().envelopeScratch }
        set { updateBrushRasterState { $0.envelopeScratch = newValue } }
    }
    /// Shared raster-mask alpha coverage: one `texture2d_array` R16Float slice per brush or AI
    /// mask, lazily (re)built by `rebuildMaskAlpha`. Nil when there are no raster masks, so other
    /// edits pay zero GPU memory (an unconditional 8-slice array at export resolution would be
    /// ~1-1.5GB). Sized to the render source and sampled by `editAdjustments` in source UV space.
    nonisolated private(set) var brushAlphaTexture: MTLTexture? {
        get { brushRasterStateSnapshot().alphaTexture }
        set { updateBrushRasterState { $0.alphaTexture = newValue } }
    }
    /// A 1×1×1 zeroed R16Float array bound to `editAdjustments`' brush-alpha slot whenever there
    /// are no raster masks, so the kernel's `texture2d_array` argument is always satisfied (Metal
    /// requires every declared texture bound) — it's never sampled in that case (no mask sets
    /// maskType == 1).
    nonisolated private let emptyBrushAlphaHandle: StableMetalHandle<MTLTexture>
    /// Cache guarding `refreshMaskAlpha`: the raster-mask sources + resolution the current
    /// `brushAlphaTexture` was rasterized from. `updateParams` runs per slider drag, but raster
    /// sources change only on paint/mask refinement/undo/image-load — comparing against this skips
    /// the full-res rebuild (a synchronous GPU rasterization) on every unrelated tonal edit.
    nonisolated private var lastBuiltMaskAlphaSources: [MaskAlphaSource] {
        get { brushRasterStateSnapshot().lastBuiltSources }
        set { updateBrushRasterState { $0.lastBuiltSources = newValue } }
    }
    nonisolated private var lastBuiltBrushSize: MTLSize {
        get { brushRasterStateSnapshot().lastBuiltSize }
        set { updateBrushRasterState { $0.lastBuiltSize = newValue } }
    }

    // MARK: - Watermark layers

    /// Per-layer watermark parameters (buffer index 4) — center/halfExtent/opacity/textureLayer,
    /// up to `maxWatermarks` entries. Rewritten (cheaply) on every `updateParams`/
    /// `refreshWatermarkParams` call; the texture array behind it is only reloaded when the
    /// referenced asset IDs actually change (see `lastBuiltWatermarkAssetIDs`).
    nonisolated private let watermarkParamsBufferHandle: StableMetalHandle<MTLBuffer?>
    /// Deduped-by-asset watermark texture array (texture index 4), one RGBA8 premultiplied
    /// slice per distinct library asset referenced by the active watermark layers. Nil when
    /// there are none, so non-watermark edits pay zero extra GPU memory.
    nonisolated private var watermarkTexture: MTLTexture? {
        get { watermarkStateSnapshot().texture }
        set { updateWatermarkState { $0.texture = newValue } }
    }
    /// A 1×1×1 fully-transparent placeholder bound to `editAdjustments`' watermark-texture slot
    /// whenever there are no active watermark layers, so the kernel's texture argument is
    /// always satisfied (mirrors `emptyBrushAlpha`).
    nonisolated private let emptyWatermarkTextureHandle: StableMetalHandle<MTLTexture>
    /// Cache guarding the texture (re)decode in `loadWatermarkTextures`: the distinct asset IDs
    /// the current `watermarkTexture` was built from.
    nonisolated private var lastBuiltWatermarkAssetIDs: [UUID] {
        get { watermarkStateSnapshot().lastBuiltAssetIDs }
        set { updateWatermarkState { $0.lastBuiltAssetIDs = newValue } }
    }
    /// Per-asset (slice index, decoded aspect ratio) from the last texture build — reused by
    /// `refreshWatermarkParams` when the asset-ID cache above hits, so a position/size/opacity-only
    /// change doesn't force a redecode.
    nonisolated private var lastBuiltWatermarkAspects: [UUID: (slice: Int, aspect: Double)] {
        get { watermarkStateSnapshot().lastBuiltAspects }
        set { updateWatermarkState { $0.lastBuiltAspects = newValue } }
    }
    /// Active display-frame watermark layers from the most recent params upload. Viewport-only
    /// changes do not call `updateParams`, so crop/uncrop viewport updates reuse these layers to
    /// recompute watermark sizes against the frame currently being displayed.
    nonisolated private var activeDisplayWatermarkLayers: [WatermarkLayer] {
        get { watermarkStateSnapshot().activeDisplayLayers }
        set { updateWatermarkState { $0.activeDisplayLayers = newValue } }
    }
    nonisolated private var cachedWatermarkFrame: UInt32 {
        get { watermarkStateSnapshot().frame }
        set { updateWatermarkState { $0.frame = newValue } }
    }
    nonisolated private var cachedWatermarkImageSize: MTLSize {
        get { watermarkStateSnapshot().imageSize }
        set { updateWatermarkState { $0.imageSize = newValue } }
    }

    // MARK: - Color Transform layers

    /// Fixed 33³ LUT slots packed as `[mask slot × 33 blue slices]`. Identity data occupies
    /// slots without a valid imported cube, so malformed/missing LUTs safely no-op.
    /// 3-slot ring buffer of 3D color LUT texture arrays (4 slots × 33×33×33 RGBA16F).
    /// Rotating slots on every LUT change prevents CPU `replace(region:)` writes from racing
    /// in-flight live preview and scope GPU frames.
    nonisolated private let colorLUTTextureRing: LUTTextureRingBuffer
    var colorLUTTexture: MTLTexture { colorLUTTextureRing.activeTexture }

    /// Process-wide cache of parsed & resampled `.cube` payloads keyed by data so switching
    /// between LUT-graded photos or re-entering Develop avoids re-parsing on `@MainActor`.
    nonisolated private static let sharedParsedColorLUTCache = ParsedColorLUTCache()

    nonisolated private final class ParsedColorLUTCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [Data: (parsed: ParsedCubeLUT, halfSlices: [[UInt16]])] = [:]
        private var order: [Data] = []
        private let capacity = 32

        func entry(for data: Data) -> (parsed: ParsedCubeLUT, halfSlices: [[UInt16]])? {
            lock.withLock { entries[data] }
        }

        func insert(_ value: (parsed: ParsedCubeLUT, halfSlices: [[UInt16]]), for data: Data) {
            lock.withLock {
                if entries[data] == nil {
                    order.append(data)
                    while order.count > capacity {
                        let evicted = order.removeFirst()
                        entries.removeValue(forKey: evicted)
                    }
                }
                entries[data] = value
            }
        }
    }
    nonisolated private static let colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    /// Dedicated serialized owner for export rendering. The public `MetalEditPipeline` static
    /// methods are only compatibility facades; this object alone owns the queue and the reusable
    /// offscreen pipeline. Keeping queue submission, cancellation and resource lifetime together
    /// prevents live-preview instances from becoming accidental export executors.
    nonisolated private final class OffscreenRendererExecutor: @unchecked Sendable {
        /// Carries a non-Sendable `CIImage` across the render-queue hop. The render only reads the
        /// image and the box is never shared, so transferring the reference is safe.
        private struct CIImageBox: @unchecked Sendable {
            let image: CIImage?
        }

        private let queue: DispatchSerialQueue
        private let worker: MetalOffscreenRenderWorker
        private let pipeline: MetalEditPipeline?
        private var pressureRegistration: ImageMemoryCoordinator.Registration?

        init(label: String) {
            let ownerQueue = DispatchSerialQueue(
                label: label,
                qos: .userInitiated,
                autoreleaseFrequency: .workItem
            )
            queue = ownerQueue
            worker = MetalOffscreenRenderWorker(renderQueue: ownerQueue)
            if let device = MTLCreateSystemDefaultDevice(),
               let commandQueue = device.makeCommandQueue() {
                pipeline = MetalEditPipeline(
                    device: device,
                    commandQueue: commandQueue,
                    stateExecutor: .offscreenRenderQueue(ownerQueue)
                )
            } else {
                pipeline = nil
            }
            // Critical pressure: drop whatever Core Image still caches (programs, any
            // intermediates). Hop onto the owner queue so this never races a render.
            if let pipeline {
                pressureRegistration = ImageMemoryCoordinator.shared.registerPressureEviction(
                    level: .critical
                ) {
                    // The executor (and its engine) live for the whole process.
                    ownerQueue.async {
                        pipeline.clearCoreImageCaches()
                        pipeline.releaseCachedWatermarkTexture()
                    }
                }
            }
        }

        func render(
            source: CIImage,
            settings: CameraRawSettings?,
            exifOrientation: Int,
            cropToOutput: Bool,
            outputSize: CGSize? = nil
        ) -> CIImage? {
            // A synchronous recursive submission would deadlock. Assert the calling contract at
            // the facade boundary, before Dispatch attempts to wait on its own serial executor.
            dispatchPrecondition(condition: .notOnQueue(queue))
            let input = CIImageBox(image: source)
            return queue.sync {
                dispatchPrecondition(condition: .onQueue(queue))
                return pipeline?.renderOffscreenSerial(
                    source: input.image,
                    settings: settings,
                    exifOrientation: exifOrientation,
                    cropToOutput: cropToOutput,
                    outputSize: outputSize
                )
            }
        }

        func retainedTransientTextureCount() -> Int {
            dispatchPrecondition(condition: .notOnQueue(queue))
            return queue.sync { pipeline?.retainedTransientRenderTextureCount ?? 0 }
        }

        func hasCachedWatermarkTexture() -> Bool {
            dispatchPrecondition(condition: .notOnQueue(queue))
            return queue.sync { pipeline?.hasCachedWatermarkTexture ?? false }
        }

        func evictForMemoryPressure() {
            dispatchPrecondition(condition: .notOnQueue(queue))
            queue.sync {
                pipeline?.clearCoreImageCaches()
                pipeline?.releaseCachedWatermarkTexture()
            }
        }

        func renderAsync(
            source: CIImage,
            settings: CameraRawSettings?,
            exifOrientation: Int,
            cropToOutput: Bool
        ) async -> CIImage? {
            if Task.isCancelled { return nil }
            let input = CIImageBox(image: source)
            return await worker.render {
                dispatchPrecondition(condition: .onQueue(self.queue))
                return self.pipeline?.renderOffscreenSerial(
                    source: input.image,
                    settings: settings,
                    exifOrientation: exifOrientation,
                    cropToOutput: cropToOutput
                )
            }
        }
    }

    nonisolated private static let offscreenRenderer = OffscreenRendererExecutor(
        label: "com.aagedal.photo-agent.offscreen-render"
    )

    /// Created on the first export, so a session that never exports pays nothing for it.
    nonisolated private static let exportOffscreenRenderer = OffscreenRendererExecutor(
        label: "com.aagedal.photo-agent.offscreen-render.export"
    )

    nonisolated private static var laneOffscreenRenderer: OffscreenRendererExecutor {
        switch OffscreenRenderLane.current {
        case .interactive: offscreenRenderer
        case .export: exportOffscreenRenderer
        }
    }

    /// Max 2D texture dimension. Metal exposes no runtime query for this; every macOS GPU
    /// family (Apple and Mac2) caps a 2D texture at 16384 px per side, so we use that.
    nonisolated private static let maxTextureDimension = 16384

    nonisolated private final class AuxiliaryCIContextStore: @unchecked Sendable {
        private let lock = NSLock()
        private var precache: CIContext?

        func precacheContext(create: () -> CIContext) -> CIContext {
            if let existing = lock.withLock({ precache }) { return existing }
            let created = create()
            return lock.withLock {
                if let existing = precache { return existing }
                precache = created
                return created
            }
        }

        func clearCaches() {
            let precacheContext = lock.withLock { precache }
            precacheContext?.clearCaches()
        }
    }

    private let ciContext: CIContext
    private let auxiliaryCIContexts = AuxiliaryCIContextStore()

    /// Dedicated pooled CIContext for background adjacent-image precaching so slow background RAW
    /// demosaics never lock-contend with foreground `makeSourceTexture` uploads while avoiding
    /// per-instance Metal shader cache churn.
    nonisolated private var precacheCIContext: CIContext {
        auxiliaryCIContexts.precacheContext {
            MetalPipelineStateCache.shared.ciContext(
                device: device,
                purpose: "precache",
                workingFormat: .RGBAh,
                workingColorSpace: Self.colorSpace,
                cacheIntermediates: false
            )
        }
    }

    /// Touches static lookup tables off-main so their one-time computation never runs on `@MainActor`.
    nonisolated static func prewarmStaticTables() {
        _ = identityColorLUTSliceHalfs
    }

    nonisolated var hasSourceTexture: Bool { sourceTexture != nil }

    /// Bumped whenever the source texture is published or cleared (see `SourceState`).
    nonisolated var sourceTextureRevision: UInt64 { sourceState.currentRevision }

    /// Source texture dimensions for viewport calculations (resolution-stable).
    nonisolated var sourceTextureSize: CGSize? {
        guard let tex = sourceTexture else { return nil }
        return CGSize(width: tex.width, height: tex.height)
    }

    /// Converts an array of `Float` values to IEEE 754 half-precision `UInt16` values
    /// using Accelerate, avoiding `Float16` which is unavailable on macOS.
    nonisolated private static func floatsToHalfs(_ floats: [Float]) -> [UInt16] {
        var input = floats
        var output = [UInt16](repeating: 0, count: floats.count)
        input.withUnsafeMutableBufferPointer { srcPtr in
            output.withUnsafeMutableBufferPointer { dstPtr in
                var src = vImage_Buffer(data: srcPtr.baseAddress!, height: 1,
                                        width: vImagePixelCount(floats.count),
                                        rowBytes: floats.count * MemoryLayout<Float>.size)
                var dst = vImage_Buffer(data: dstPtr.baseAddress!, height: 1,
                                        width: vImagePixelCount(floats.count),
                                        rowBytes: floats.count * MemoryLayout<UInt16>.size)
                vImageConvert_PlanarFtoPlanar16F(&src, &dst, 0)
            }
        }
        return output
    }

    /// Creates a live-preview pipeline. Its mutable render state belongs to the main thread;
    /// expensive source uploads and adjacent-image precaching remain explicitly worker-safe.
    nonisolated fileprivate convenience init?(
        device: MTLDevice,
        commandQueue: MTLCommandQueue,
        imageMemoryCoordinator: ImageMemoryCoordinator = .shared,
        enablesSpeculativePrecache: Bool = true
    ) {
        precondition(Thread.isMainThread, "Live MetalEditPipeline instances must be created on the main thread")
        self.init(
            device: device,
            commandQueue: commandQueue,
            stateExecutor: .mainThread,
            imageMemoryCoordinator: imageMemoryCoordinator,
            enablesSpeculativePrecache: enablesSpeculativePrecache
        )
    }

    nonisolated private init?(
        device: MTLDevice,
        commandQueue: MTLCommandQueue,
        stateExecutor: StateExecutor,
        imageMemoryCoordinator: ImageMemoryCoordinator = .shared,
        enablesSpeculativePrecache: Bool = true
    ) {
        self.device = device
        self.commandQueue = commandQueue
        let isLiveMain: Bool
        if case .mainThread = stateExecutor { isLiveMain = true } else { isLiveMain = false }
        // Only live foreground engines upload/precache sources asynchronously; offscreen and
        // Clean Feed pipelines share `commandQueue` instead of allocating idle queues.
        self.sourceUploadQueue = isLiveMain ? (device.makeCommandQueue() ?? commandQueue) : commandQueue
        self.precacheQueue = (isLiveMain && enablesSpeculativePrecache)
            ? (device.makeCommandQueue() ?? commandQueue)
            : commandQueue
        self.stateExecutor = stateExecutor
        self.imageMemoryCoordinator = imageMemoryCoordinator

        guard let editState = MetalPipelineStateCache.shared.computePipelineState(
            device: device,
            functionName: "editAdjustments"
        ) else {
            return nil
        }
        self.pipelineState = editState

        let redactStates = RedactKernel.allCases.compactMap { kernel in
            MetalPipelineStateCache.shared.computePipelineState(
                device: device,
                functionName: kernel.functionName
            )
        }
        self.redactPipelineStates = redactStates.count == RedactKernel.allCases.count ? redactStates : []

        // Brush-mask rasterization pipelines (optional — graceful degradation if missing).
        self.stampBrushPipelineState = MetalPipelineStateCache.shared.computePipelineState(
            device: device,
            functionName: "stampBrush"
        )
        self.clearBrushAlphaPipelineState = MetalPipelineStateCache.shared.computePipelineState(
            device: device,
            functionName: "clearBrushAlpha"
        )
        self.clearBrushRegionPipelineState = MetalPipelineStateCache.shared.computePipelineState(
            device: device,
            functionName: "clearBrushRegion"
        )
        self.compositeBrushPipelineState = MetalPipelineStateCache.shared.computePipelineState(
            device: device,
            functionName: "compositeBrushStroke"
        )
        self.compositeBrushFromBasePipelineState = MetalPipelineStateCache.shared.computePipelineState(
            device: device,
            functionName: "compositeBrushStrokeFromBase"
        )
        self.blitRasterMaskPipelineState = MetalPipelineStateCache.shared.computePipelineState(
            device: device,
            functionName: "blitRasterMask"
        )
        self.buildLuminanceMattePipelineState = MetalPipelineStateCache.shared.computePipelineState(
            device: device,
            functionName: "buildLuminanceMatte"
        )
        self.blurLuminanceMatte1DPipelineState = MetalPipelineStateCache.shared.computePipelineState(
            device: device,
            functionName: "blurLuminanceMatte1D"
        )

        let contextPurpose: String
        if case .offscreenRenderQueue = stateExecutor {
            contextPurpose = "offscreen"
        } else {
            contextPurpose = "live"
        }
        self.ciContext = MetalPipelineStateCache.shared.ciContext(
            device: device,
            purpose: contextPurpose,
            workingFormat: .RGBAh,
            workingColorSpace: Self.colorSpace,
            cacheIntermediates: false
        )
        self.paramsBufferHandle = StableMetalHandle(resource: device.makeBuffer(
            length: MemoryLayout<EditParams>.stride,
            options: .storageModeShared
        ))
        self.maskBufferHandle = StableMetalHandle(resource: device.makeBuffer(
            length: MemoryLayout<MaskParams>.stride * Self.maxMaskBufferSlots,
            options: .storageModeShared
        ))
        self.hslBufferHandle = StableMetalHandle(resource: device.makeBuffer(
            length: MemoryLayout<HSLParams>.stride,
            options: .storageModeShared
        ))
        self.orderBufferHandle = StableMetalHandle(resource: device.makeBuffer(
            length: MemoryLayout<UInt32>.stride * Self.maxOrderEntries,
            options: .storageModeShared
        ))
        self.watermarkParamsBufferHandle = StableMetalHandle(resource: device.makeBuffer(
            length: MemoryLayout<WatermarkParams>.stride * Self.maxWatermarks,
            options: .storageModeShared
        ))
        metalPipelineLog.info("MaskParams stride=\(MemoryLayout<MaskParams>.stride) size=\(MemoryLayout<MaskParams>.size) alignment=\(MemoryLayout<MaskParams>.alignment)")
        metalPipelineLog.info("EditParams stride=\(MemoryLayout<EditParams>.stride) size=\(MemoryLayout<EditParams>.size) alignment=\(MemoryLayout<EditParams>.alignment)")
        metalPipelineLog.info("HSLParams stride=\(MemoryLayout<HSLParams>.stride) size=\(MemoryLayout<HSLParams>.size) alignment=\(MemoryLayout<HSLParams>.alignment)")

        // Create a 2-entry identity LUT: maps input → input (linear ramp from domainMin to domainMax).
        // Always bound at texture index 2 to avoid Metal validation errors on unbound textures.
        // rgba16Float: R/G/B channels carry per-channel LUT, A unused.
        let identityDesc = MTLTextureDescriptor()
        identityDesc.textureType = .type1D
        identityDesc.pixelFormat = .rgba16Float
        identityDesc.width = 2
        identityDesc.usage = .shaderRead
        identityDesc.storageMode = .shared
        guard let identityTex = device.makeTexture(descriptor: identityDesc) else { return nil }
        let dMin = ToneCurveGenerator.domainMin
        let dMax = ToneCurveGenerator.domainMax
        var identityData = Self.floatsToHalfs([dMin, dMin, dMin, 0, dMax, dMax, dMax, 0])
        identityTex.replace(region: MTLRegionMake1D(0, 2), mipmapLevel: 0,
                            withBytes: &identityData, bytesPerRow: 2 * 4 * MemoryLayout<UInt16>.size)
        self.identityLutTextureHandle = StableMetalHandle(resource: identityTex)

        // 1×1×1 zeroed brush-alpha placeholder (always-bound fallback; see property doc).
        let emptyBrushDesc = MTLTextureDescriptor()
        emptyBrushDesc.textureType = .type2DArray
        emptyBrushDesc.pixelFormat = .r16Float
        emptyBrushDesc.width = 1
        emptyBrushDesc.height = 1
        emptyBrushDesc.arrayLength = 1
        emptyBrushDesc.usage = .shaderRead
        emptyBrushDesc.storageMode = .shared
        guard let emptyBrushTex = device.makeTexture(descriptor: emptyBrushDesc) else { return nil }
        var zeroHalf: UInt16 = 0
        emptyBrushTex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, slice: 0,
                              withBytes: &zeroHalf, bytesPerRow: MemoryLayout<UInt16>.size,
                              bytesPerImage: MemoryLayout<UInt16>.size)
        self.emptyBrushAlphaHandle = StableMetalHandle(resource: emptyBrushTex)

        // 1×1×1 fully-transparent watermark-texture placeholder (always-bound fallback; see
        // property doc). Zeroed — alpha 0 means applyWatermark's blend is a no-op even if a
        // stray order-buffer entry somehow pointed at it. Same sRGB-tagged format as the real
        // watermark texture array (see loadWatermarkTextures) so binding either one is valid
        // for the same shader texture argument.
        let emptyWatermarkDesc = MTLTextureDescriptor()
        emptyWatermarkDesc.textureType = .type2DArray
        emptyWatermarkDesc.pixelFormat = .rgba8Unorm_srgb
        emptyWatermarkDesc.width = 1
        emptyWatermarkDesc.height = 1
        emptyWatermarkDesc.arrayLength = 1
        emptyWatermarkDesc.usage = .shaderRead
        emptyWatermarkDesc.storageMode = .shared
        guard let emptyWatermarkTex = device.makeTexture(descriptor: emptyWatermarkDesc) else { return nil }
        var zeroRGBA: UInt32 = 0
        emptyWatermarkTex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, slice: 0,
                                  withBytes: &zeroRGBA, bytesPerRow: MemoryLayout<UInt32>.size,
                                  bytesPerImage: MemoryLayout<UInt32>.size)
        self.emptyWatermarkTextureHandle = StableMetalHandle(resource: emptyWatermarkTex)

        // Pre-allocate a 3-slot ring buffer of 4096-entry 1D RGBA16F LUT textures (~32KB each).
        // R/G/B channels carry per-channel LUT for curve editor support.
        // Rotating slots on every upload prevents 120 Hz drags from racing in-flight GPU reads.
        let lutDesc = MTLTextureDescriptor()
        lutDesc.textureType = .type1D
        lutDesc.pixelFormat = .rgba16Float
        lutDesc.width = ToneCurveGenerator.lutSize
        lutDesc.usage = .shaderRead
        lutDesc.storageMode = .shared
        var lutSlots: [MTLTexture] = []
        lutSlots.reserveCapacity(3)
        for _ in 0..<3 {
            guard let tex = device.makeTexture(descriptor: lutDesc) else { return nil }
            lutSlots.append(tex)
        }
        self.lutTextureRing = LUTTextureRingBuffer(slots: lutSlots)

        let colorDesc = MTLTextureDescriptor()
        colorDesc.textureType = .type2DArray
        colorDesc.pixelFormat = .rgba16Float
        colorDesc.width = Self.colorLUTSize
        colorDesc.height = Self.colorLUTSize
        colorDesc.arrayLength = Self.maxColorLUTs * Self.colorLUTSize
        colorDesc.usage = .shaderRead
        colorDesc.storageMode = .shared
        var colorSlots: [MTLTexture] = []
        colorSlots.reserveCapacity(3)
        for _ in 0..<3 {
            guard let tex = device.makeTexture(descriptor: colorDesc) else { return nil }
            for slot in 0..<Self.maxColorLUTs {
                Self.writeIdentityColorLUT(into: tex, slot: slot)
            }
            colorSlots.append(tex)
        }
        self.colorLUTTextureRing = LUTTextureRingBuffer(slots: colorSlots)
        // Only live foreground engines that actually precache adjacent images should claim a
        // `.developSpeculative` budget share; Clean Feed and offscreen engines never fill it.
        if case .offscreenRenderQueue = stateExecutor { return }
        let cacheState = speculativeTextureCacheState
        if enablesSpeculativePrecache {
            let registration = imageMemoryCoordinator.register(
                kind: .developSpeculative,
                cancelSpeculativeWork: { [weak self] in
                    self?.speculativePrecacheGate.cancelAndSuppress()
                },
                applyLimit: { [weak cacheState] limit in
                    cacheState?.setTotalCostLimit(limit)
                },
                evict: { [weak cacheState] in
                    cacheState?.removeAll()
                }
            )
            cacheState.installMemoryRegistration(registration)
        }
        // Flush Core Image intermediates and cached watermark arrays on live engines under
        // critical memory pressure (matching OffscreenRendererExecutor).
        let criticalRegistration = imageMemoryCoordinator.registerPressureEviction(
            level: .critical
        ) { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.clearCoreImageCaches()
                self.releaseCachedWatermarkTexture()
            }
        }
        cacheState.installCriticalPressureRegistration(criticalRegistration)
    }

    /// Enforces the executor contract that makes this type's remaining unchecked mutable
    /// render state serial. Keep this at public state-entry boundaries, before early returns.
    nonisolated private func preconditionOnStateExecutor() {
        switch stateExecutor {
        case .mainThread:
            precondition(
                Thread.isMainThread,
                "Live MetalEditPipeline render state must be accessed on the main thread"
            )
        case let .offscreenRenderQueue(queue):
            dispatchPrecondition(condition: .onQueue(queue))
        }
    }

    // MARK: - Source Texture Upload

    /// Generates a full mip chain for a just-populated source texture, synchronously. The
    /// Anonymizer effect's mosaic/blur sampling fetches an explicit LOD (compute kernels have
    /// no implicit screen-space derivatives the way fragment shaders do), so every source
    /// texture the edit kernel might read from needs mips, not just level 0. Cheap relative to
    /// the CIContext render that just populated level 0 — a one-time cost per image load/export,
    /// not per frame.
    nonisolated private static func generateMipmaps(for texture: MTLTexture, commandQueue: MTLCommandQueue) {
        guard texture.mipmapLevelCount > 1,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let blit = commandBuffer.makeBlitCommandEncoder() else { return }
        blit.generateMipmaps(for: texture)
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
    }

    /// Renders source pixels into a fully populated texture without publishing it. Publication is
    /// a separate step so the live-preview facade can generation-gate the final state mutation.
    nonisolated private func makeSourceTexture(_ ciImage: CIImage) -> MTLTexture? {
        var ciImage = ciImage
        // Metal can't allocate a 2D texture past the device limit (stitched panoramas and other
        // oversized non-RAW sources). Downscale to fit, as `renderOffscreen` does; Develop
        // geometry is normalized, so only 1:1 zoom detail is affected.
        let maxDim = CGFloat(Self.maxTextureDimension)
        if ciImage.extent.width > maxDim || ciImage.extent.height > maxDim {
            let scale = min(maxDim / ciImage.extent.width, maxDim / ciImage.extent.height)
            metalPipelineLog.info("makeSourceTexture: downscaling \(Int(ciImage.extent.width))x\(Int(ciImage.extent.height)) by \(scale, format: .fixed(precision: 4)) to fit max texture dim \(Int(maxDim))")
            ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        let extent = ciImage.extent
        guard extent.width > 0, extent.height > 0 else { return nil }

        let width = Int(extent.width)
        let height = Int(extent.height)
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: width,
            height: height,
            mipmapped: true
        )
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private

        guard let texture = device.makeTexture(descriptor: desc),
              let commandBuffer = sourceUploadQueue.makeCommandBuffer() else { return nil }

        let destination = CIRenderDestination(
            width: width,
            height: height,
            pixelFormat: .rgba16Float,
            commandBuffer: commandBuffer,
            mtlTextureProvider: { texture }
        )
        destination.isFlipped = true
        destination.colorSpace = Self.colorSpace

        let translated = ciImage.transformed(by: CGAffineTransform(
            translationX: -extent.origin.x,
            y: -extent.origin.y
        ))

        do {
            try ciContext.startTask(
                toRender: translated,
                from: CGRect(x: 0, y: 0, width: width, height: height),
                to: destination,
                at: .zero
            )
        } catch {
            return nil
        }

        // Encode mipmap generation into the same command buffer (single commit + single wait).
        if texture.mipmapLevelCount > 1,
           let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
        }

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed else { return nil }
        return texture
    }

    /// Renders the source CIImage to an MTLTexture. Call once per image load (not per frame).
    /// `exifOrientation` is the orientation already baked into the CIImage's pixels —
    /// used by `updateParams` to transform sensor-frame mask geometry to match.
    ///
    /// This unscoped entry remains for isolated pipeline callers. Interactive Develop uses the
    /// generation-bearing overload below so navigation can invalidate an in-flight upload.
    nonisolated func uploadSourceImage(_ ciImage: CIImage, exifOrientation: Int = 1) {
        // Unscoped callers use the upload itself as their foreground-source boundary.
        speculativePrecacheGate.resume()
        guard let texture = makeSourceTexture(ciImage) else { return }
        setSourceTexture(texture, orientation: exifOrientation)
        // Share the same texture object with the clean-feed mirror (zero-copy).
        mirror?.setSourceTexture(texture, orientation: exifOrientation)
    }

    /// Publishes only when the image session that requested the upload is still active. The gate
    /// covers both the editor and its Clean Feed mirror as one atomic publication boundary.
    @discardableResult
    nonisolated func uploadSourceImage(
        _ ciImage: CIImage,
        exifOrientation: Int = 1,
        sessionGeneration: UInt64
    ) -> Bool {
        guard let texture = makeSourceTexture(ciImage) else { return false }
        return sourcePublicationGate.publishIfCurrent(
            sessionGeneration: sessionGeneration
        ) { [self] in
            setSourceTexture(texture, orientation: exifOrientation)
            mirror?.setSourceTexture(texture, orientation: exifOrientation)
        }
    }

    // MARK: - LUT Upload

    /// Precomputed 33³ identity color LUT slices in IEEE 754 half-float format, shared across
    /// all 8 mask slots and all pipeline instances so `init` doesn't compute 287,496 float→half
    /// entries on the main thread every time a pipeline is created.
    nonisolated private static let identityColorLUTSliceHalfs: [[UInt16]] = {
        let size = colorLUTSize
        let maximum = Float(size - 1)
        var slices: [[UInt16]] = []
        slices.reserveCapacity(size)
        var floats = [Float](repeating: 0, count: size * size * 4)
        for blue in 0..<size {
            let b = Float(blue) / maximum
            for green in 0..<size {
                let g = Float(green) / maximum
                for red in 0..<size {
                    let offset = (green * size + red) * 4
                    floats[offset] = Float(red) / maximum
                    floats[offset + 1] = g
                    floats[offset + 2] = b
                    floats[offset + 3] = 1
                }
            }
            slices.append(floatsToHalfs(floats))
        }
        return slices
    }()

    nonisolated private static func writeIdentityColorLUT(into texture: MTLTexture, slot: Int) {
        let size = Self.colorLUTSize
        let slices = Self.identityColorLUTSliceHalfs
        let bytesPerRow = size * 4 * MemoryLayout<UInt16>.size
        let bytesPerImage = size * size * 4 * MemoryLayout<UInt16>.size
        for blue in 0..<size {
            slices[blue].withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                texture.replace(
                    region: MTLRegionMake2D(0, 0, size, size),
                    mipmapLevel: 0,
                    slice: slot * size + blue,
                    withBytes: base,
                    bytesPerRow: bytesPerRow,
                    bytesPerImage: bytesPerImage
                )
            }
        }
    }

    /// Parses/resamples only changed `.cube` payloads and packs them into `0..<maxColorLUTs`
    /// in the next ring-buffer texture so in-flight GPU frames never race CPU writes.
    /// Returns a mapping from mask-buffer index → allocated LUT slot. Invalid data becomes
    /// identity; the UI reports validation errors before committing imports, but this defensive
    /// fallback also protects hand-edited XMP.
    nonisolated private func refreshColorLUTs(_ masks: [MaskAdjustment]) -> [Int: Int] {
        withExecutorOwnedCacheState { cacheState in
            var slotByMaskIndex: [Int: Int] = [:]
            var slotData = [Data?](repeating: nil, count: Self.maxColorLUTs)
            var nextSlot = 0
            for (maskIndex, mask) in masks.enumerated() where mask.colorTransform?.mode == .lut {
                guard nextSlot < Self.maxColorLUTs else { break }
                slotByMaskIndex[maskIndex] = nextSlot
                slotData[nextSlot] = mask.colorTransform?.lutData
                nextSlot += 1
            }
            let anyChanged = (0..<Self.maxColorLUTs).contains { slotData[$0] != cacheState.lastBuiltColorLUTData[$0] }
            guard anyChanged else { return slotByMaskIndex }

            var lutsInUse = Set<Data>()
            var resolvedEntries: [(parsed: ParsedCubeLUT, halfSlices: [[UInt16]])?] = Array(
                repeating: nil, count: Self.maxColorLUTs
            )
            for slot in 0..<Self.maxColorLUTs {
                let data = slotData[slot]
                if let data { lutsInUse.insert(data) }
                cacheState.lastBuiltColorLUTData[slot] = data
                cacheState.parsedColorLUTs[slot] = nil
                guard let data else { continue }
                if let cached = cacheState.colorLUTsByData[data] ?? Self.sharedParsedColorLUTCache.entry(for: data) {
                    cacheState.colorLUTsByData[data] = cached
                    cacheState.parsedColorLUTs[slot] = cached.parsed
                    resolvedEntries[slot] = cached
                } else {
                    do {
                        let parsed = try CubeLUTParser.parse(data)
                        let built: (parsed: ParsedCubeLUT, halfSlices: [[UInt16]]) = (
                            parsed: parsed,
                            halfSlices: parsed.resampledSlices(size: Self.colorLUTSize).map(Self.floatsToHalfs)
                        )
                        cacheState.colorLUTsByData[data] = built
                        Self.sharedParsedColorLUTCache.insert(built, for: data)
                        cacheState.parsedColorLUTs[slot] = built.parsed
                        resolvedEntries[slot] = built
                    } catch {
                        metalPipelineLog.error("Invalid color LUT in slot \(slot): \(error.localizedDescription)")
                    }
                }
            }

            let nextRingSlot = colorLUTTextureRing.nextWritableSlot()
            let targetTexture = nextRingSlot.texture
            for slot in 0..<Self.maxColorLUTs {
                guard let entry = resolvedEntries[slot] else {
                    Self.writeIdentityColorLUT(into: targetTexture, slot: slot)
                    continue
                }
                for (blue, halfSlice) in entry.halfSlices.enumerated() {
                    var halfs = halfSlice
                    targetTexture.replace(
                        region: MTLRegionMake2D(0, 0, Self.colorLUTSize, Self.colorLUTSize),
                        mipmapLevel: 0,
                        slice: slot * Self.colorLUTSize + blue,
                        withBytes: &halfs,
                        bytesPerRow: Self.colorLUTSize * 4 * MemoryLayout<UInt16>.size,
                        bytesPerImage: Self.colorLUTSize * Self.colorLUTSize * 4
                            * MemoryLayout<UInt16>.size
                    )
                }
            }
            colorLUTTextureRing.publish(slotIndex: nextRingSlot.index)
            cacheState.colorLUTsByData = cacheState.colorLUTsByData.filter { lutsInUse.contains($0.key) }
            return slotByMaskIndex
        }
    }

    /// Updates the pre-allocated 4096-entry RGBA LUT texture in-place (~32KB, no allocation).
    /// R/G/B channels carry independent per-channel tone curves.
    nonisolated private func uploadLUT(r: [Float], g: [Float], b: [Float]) {
        withExecutorOwnedCacheState { cacheState in
            let count = r.count
            // Interleave R, G, B, A(0) into the reusable scratch buffer, then convert to half.
            // Fall back to a fresh allocation if the LUT size ever differs from the preallocation.
            if cacheState.lutInterleaveBuffer.count != count * 4 {
                cacheState.lutInterleaveBuffer = [Float](repeating: 0, count: count * 4)
                cacheState.float16Buffer = [UInt16](repeating: 0, count: count * 4)
            }
            for i in 0..<count {
                cacheState.lutInterleaveBuffer[i * 4 + 0] = r[i]
                cacheState.lutInterleaveBuffer[i * 4 + 1] = g[i]
                cacheState.lutInterleaveBuffer[i * 4 + 2] = b[i]
                // A channel unused, stays 0
            }
            let totalCount = cacheState.lutInterleaveBuffer.count
            cacheState.lutInterleaveBuffer.withUnsafeMutableBufferPointer { srcPtr in
                cacheState.float16Buffer.withUnsafeMutableBufferPointer { dstPtr in
                    var src = vImage_Buffer(data: srcPtr.baseAddress!, height: 1,
                                            width: vImagePixelCount(totalCount),
                                            rowBytes: totalCount * MemoryLayout<Float>.size)
                    var dst = vImage_Buffer(data: dstPtr.baseAddress!, height: 1,
                                            width: vImagePixelCount(totalCount),
                                            rowBytes: totalCount * MemoryLayout<UInt16>.size)
                    vImageConvert_PlanarFtoPlanar16F(&src, &dst, 0)
                }
            }
            let nextSlot = lutTextureRing.nextWritableSlot()
            cacheState.float16Buffer.withUnsafeBufferPointer { ptr in
                nextSlot.texture.replace(
                    region: MTLRegionMake1D(0, count),
                    mipmapLevel: 0,
                    withBytes: ptr.baseAddress!,
                    bytesPerRow: count * 4 * MemoryLayout<UInt16>.size
                )
            }
            lutTextureRing.publish(slotIndex: nextSlot.index)
        }
    }

    // MARK: - Parameter Update

    /// Converts CameraRawSettings into the GPU EditParams buffer.
    /// Generates and uploads a tone LUT when any tonal adjustment is active.
    nonisolated func updateParams(_ settings: CameraRawSettings?) {
        preconditionOnStateExecutor()
        let start = ContinuousClock.now
        guard let buffer = paramsBufferHandle.resource else { return }
        let viewport = viewportStateSnapshot()
        let liveState = liveStateSnapshot()
        var params = EditParams()
        var flags: UInt32 = 0

        guard let settings else {
            // No settings → the chain is just the (no-op) global node; drop any brush alpha,
            // watermark textures, and stale HSL adjustments so prior photo edits never bleed.
            if let hslBuffer = hslBufferHandle.resource {
                hslBuffer.contents().bindMemory(to: HSLParams.self, capacity: 1).pointee = HSLParams()
            }
            refreshBrushAlpha([], size: MTLSize(width: 0, height: 0, depth: 0))
            refreshWatermarkParams([], imageSize: MTLSize(width: 0, height: 0, depth: 0))
            activeDisplayWatermarkLayers = []
            let orderEntries = uploadLayerOrder(
                [.global], maskIndexByID: [:], watermarkIndexByID: [:]
            )
            params.orderCount = UInt32(orderEntries.count)
            replaceRenderPassPlan(with: EditRenderPassPlanner.makePlan(
                orderEntries: orderEntries,
                globalSpatialEffectsActive: false,
                anonymizerMaskIndices: []
            ))
            let ptr = buffer.contents().bindMemory(to: EditParams.self, capacity: 1)
            let existing = ptr.pointee
            params.scale = existing.scale
            params.drawableSize = existing.drawableSize
            if let texSize = sourceTextureSize, texSize.width > 0, texSize.height > 0 {
                params.sourceSize = SIMD2<Float>(Float(texSize.width), Float(texSize.height))
            } else {
                params.sourceSize = existing.sourceSize
            }
            ptr.pointee = params
            ptr.pointee.gamutClipMode = liveState.gamutClipMode
            ptr.pointee.viewportOrigin = viewport.origin
            ptr.pointee.viewportSize = viewport.size
            ptr.pointee.viewportCenter = viewport.center
            ptr.pointee.viewportRotation = viewport.rotation
            ptr.pointee.cropHalfExtent = viewport.cropHalfExtent
            // Mirror to the clean-feed pipeline (its own viewport is preserved), unless the
            // mirror is pinned to a redacted render (`holdMirrorParams`).
            if liveState.heldMirrorSettings == nil {
                mirror?.updateParams(nil)
            }
            liveState.onParamsChanged?()
            return
        }

        // 1. Tone LUT — combines exposure, contrast, blacks, shadows, highlights, whites + custom curve
        if !ToneCurveGenerator.isIdentity(settings: settings) {
            let (rLUT, gLUT, bLUT) = ToneCurveGenerator.generatePerChannelLUT(settings: settings)
            uploadLUT(r: rLUT, g: gLUT, b: bLUT)
            params.lutDomainMin = ToneCurveGenerator.domainMin
            params.lutDomainMax = ToneCurveGenerator.domainMax
            if let ev = settings.exposure2012, ev > 0.001 {
                params.globalPositiveEV = Float(ev)
            }
            flags |= (1 << 0)
        }

        // 2. Vibrance
        if let vib = settings.vibrance, vib != 0 {
            params.vibrance = Float(min(max(Double(vib) / 100.0, -1.0), 1.0))
            flags |= (1 << 1)
        }

        // 3. Saturation
        if let sat = settings.saturation, sat != 0 {
            params.saturation = Float(min(max(1.0 + Double(sat) / 100.0, 0.0), 2.0))
            flags |= (1 << 2)
        }

        // 3.5. Global density
        if let density = settings.globalDensity, density != 0 {
            params.globalDensity = Float(min(max(Double(density) / 100.0, -1.0), 1.0))
            flags |= (1 << 6)
        }

        // 3.6. Detail. Sharpness follows ACR's 0...150 amount scale; Clarity and
        // Dehaze use the standard signed -100...100 scale.
        if let sharpness = settings.sharpness, sharpness != 0 {
            params.sharpness = Float(min(max(Double(sharpness) / 150.0, 0.0), 1.0))
            flags |= (1 << 8)
        }
        if let clarity = settings.clarity2012, clarity != 0 {
            params.clarity = Float(min(max(Double(clarity) / 100.0, -1.0), 1.0))
            flags |= (1 << 9)
        }
        if let dehaze = settings.dehaze, dehaze != 0 {
            params.dehaze = Float(min(max(Double(dehaze) / 100.0, -1.0), 1.0))
            flags |= (1 << 10)
        }
        if let hr = settings.highlightReconstruction, hr > 0 {
            params.highlightReconstruction = Float(min(max(Double(hr) / 100.0, 0.0), 1.0))
            flags |= (1 << 11)
        }

        // 4. White balance — cached, only recomputes when temperature/tint change
        if let wbMatrix = computeWhiteBalanceMatrix(settings: settings) {
            params.whiteBalanceMatrix = wbMatrix
            flags |= (1 << 3)
        }

        // 5. HDR mode flag — propagated to Metal shaders for HDR-aware processing
        if settings.hdrEditMode == 1 {
            flags |= (1 << 4)
        }

        // Scene-referred RAW decodes retain values above SDR white. The shader applies their
        // SDR display roll-off only after the complete layer chain so later layers can recover
        // highlights raised by an earlier layer.
        if settings.sourceHasHDRHeadroom == true {
            flags |= (1 << 7)
        }

        // 6. Anonymizer (global) — multi-layer redaction effect or full Black Out.
        var globalRedact: RedactParameters?
        if let anon = settings.anonymizer, !anon.isEmpty {
            params.anonymizerAmount = 1
            params.anonymizerBlackOut = (anon.blackOut == true) ? 1.0 : 0.0
            flags |= (1 << 5)
            if anon.blackOut != true { globalRedact = anon.redactParameters }
        }

        if let film = settings.filmEmulation, !film.isEmpty {
            params.filmGrain = Float(min(max((film.grain ?? 0) / 100.0, 0.0), 1.0))
            params.filmGrainCoarseness = Float(min(max(film.resolvedGrainCoarseness / 100.0, 0.0), 1.0))
            params.filmHalation = Float(min(max((film.halation ?? 0) / 100.0, 0.0), 1.0))
            params.filmBloom = Float(min(max((film.bloom ?? 0) / 100.0, 0.0), 1.0))
            params.filmVignette = Float(min(max((film.vignette ?? 0) / 100.0, -1.0), 1.0))
            params.filmEdgeBlur = Float(min(max((film.edgeBlur ?? 0) / 100.0, 0.0), 1.0))
        }

        params.activeFlags = flags

        // 5. Local mask adjustments. Mask geometry is stored in the sensor (XMP)
        // frame; the source texture is display-oriented (decoders bake the
        // orientation in before upload) — transform here so every texture-backed
        // consumer gets oriented masks. The mirror forward below passes the
        // UNTRANSFORMED settings: the mirror transforms with its own state.
        let displaySettings: CameraRawSettings = {
            let orientation = sourceOrientation
            guard orientation > 1, let size = sourceTextureSize, size.height > 0 else { return settings }
            return settings
                .masksTransformedForDisplay(orientation: orientation, displayAspect: size.width / size.height)
                .watermarksTransformedForDisplay(orientation: orientation)
        }()
        // Analytic, raster, and full-frame adjustments participate together. Brush and AI masks
        // resolve coverage from a shared pre-rasterized alpha array (maskType 1);
        // ellipse/rounded-rectangle masks use the analytic SDF (0), and Secondary Globals use
        // exact full-frame coverage (2).
        let allDisplayMasks = displaySettings.localAdjustments ?? []
        let enabledMasks = allDisplayMasks.filter { $0.enabled }
        var masks = Array(enabledMasks.prefix(Self.maxMasks))
        // A muted mask normally has no GPU slot. Append the hovered/persistent overlay target
        // in the dedicated extra buffer slot (`maxMasks`) so visualizing it never evicts the
        // 16th enabled mask (including Anonymizer redaction masks), while keeping it out of
        // `enabledMaskIndexByID` so its adjustments remain muted.
        let overlayVisualizationID = liveState.maskMattePreviewMaskID
            ?? (liveState.maskOverlayModeOverride != 0 ? liveState.maskOverlayMaskID : nil)
        if let previewID = overlayVisualizationID,
           !masks.contains(where: { $0.id == previewID }),
           let previewMask = allDisplayMasks.first(where: { $0.id == previewID }) {
            masks.append(previewMask)
        }
        let maskCount = min(masks.count, Self.maxMaskBufferSlots)
        params.maskCount = UInt32(maskCount)
        let activeMasksSlice = Array(masks.prefix(maskCount))
        let lutSlotByMaskIndex = refreshColorLUTs(activeMasksSlice)
        let (maskAlphaSources, rasterSliceByShapeID) = Self.collectMaskAlphaSources(
            for: activeMasksSlice,
            allMasks: allDisplayMasks
        )

        if maskCount > 0 {
            metalPipelineLog.debug("updateParams: \(maskCount) mask(s) active")
            for (i, m) in activeMasksSlice.enumerated() {
                metalPipelineLog.debug("  mask[\(i)]: center=(\(m.geometry.centerX),\(m.geometry.centerY)) radii=(\(m.geometry.radiusX),\(m.geometry.radiusY)) feather=\(m.geometry.feather) exp=\(m.exposure ?? 0)")
            }
        }

        // Maps each enabled mask's UUID → its slot in the mask buffer, so the layer-order
        // build below can translate `.mask(id)` refs into GPU mask indices.
        var maskIndexByID: [UUID: Int] = [:]
        var enabledMaskIndexByID: [UUID: Int] = [:]
        var anonymizerMaskIndices = Set<Int>()
        var luminanceFeatherMasks: [Int: LuminanceRangeMask] = [:]
        var maskRedact: [Int: RedactParameters] = [:]
        if maskCount > 0, let maskBuf = maskBufferHandle.resource {
            let maskPtr = maskBuf.contents().bindMemory(to: MaskParams.self, capacity: Self.maxMaskBufferSlots)
            for i in 0..<maskCount {
                let mask = masks[i]
                let shape = mask.resolvedMaskShape(in: allDisplayMasks)
                maskIndexByID[mask.id] = i
                if mask.enabled { enabledMaskIndexByID[mask.id] = i }
                var mp = MaskParams()
                mp.center = SIMD2<Float>(Float(shape.geometry.centerX), Float(shape.geometry.centerY))
                mp.radii = SIMD2<Float>(Float(shape.geometry.radiusX), Float(shape.geometry.radiusY))
                mp.rotation = Float(shape.geometry.rotation * .pi / 180.0)
                mp.feather = Float(shape.geometry.feather / 100.0)
                mp.inverted = mask.inverted ? 1.0 : 0.0
                mp.amount = Float(mask.amount)
                mp.cornerRadius = Float(shape.geometry.normalizedCornerRadius)
                if let transform = mask.colorTransform {
                    if transform.mode == .lut, lutSlotByMaskIndex[i] == nil {
                        // Overflow LUT (> maxColorLUTs) has no allocated 3D texture slot:
                        // skip executing it so it does not alias and re-apply slot 0.
                        enabledMaskIndexByID.removeValue(forKey: mask.id)
                        mp.maskType = 3
                        mp.amount = 0
                        maskPtr[i] = mp
                        continue
                    }
                    let lutSlot = lutSlotByMaskIndex[i] ?? 0
                    mp.maskType = 3
                    mp.brushLayer = UInt32(lutSlot * Self.colorLUTSize)
                    mp.activeFlags = transform.mode == .lut ? 1 : 2
                    mp.temperature = Float(transform.inputSpace.gpuIndex)
                    mp.tint = Float(transform.outputSpace.gpuIndex)
                    if let cube = withExecutorOwnedCacheState({ $0.parsedColorLUTs[lutSlot] }) {
                        mp.center = SIMD2<Float>(cube.domainMin.x, cube.domainMin.y)
                        mp.rotation = cube.domainMin.z
                        mp.radii = SIMD2<Float>(cube.domainMax.x, cube.domainMax.y)
                        mp.feather = cube.domainMax.z
                    } else {
                        mp.center = .zero
                        mp.rotation = 0
                        mp.radii = SIMD2<Float>(repeating: 1)
                        mp.feather = 1
                    }
                    maskPtr[i] = mp
                    continue
                } else if mask.isFullFrame {
                    mp.maskType = 2
                } else if let slice = rasterSliceByShapeID[shape.id] {
                    mp.maskType = 1
                    mp.brushLayer = UInt32(slice)
                } else if let gradient = shape.linearGradient {
                    mp.maskType = 4
                    mp.center = SIMD2<Float>(Float(gradient.startX), Float(gradient.startY))
                    mp.radii = SIMD2<Float>(Float(gradient.endX), Float(gradient.endY))
                }

                var maskFlags: UInt32 = 0
                if let exp = mask.exposure, exp != 0 {
                    mp.exposure = Float(exp)
                    maskFlags |= (1 << 0)
                }
                if let con = mask.contrast, con != 0 {
                    mp.contrast = Float(Double(con) / 100.0)
                    maskFlags |= (1 << 1)
                }
                if let hi = mask.highlights, hi != 0 {
                    mp.highlights = Float(Double(hi) / 100.0)
                    maskFlags |= (1 << 2)
                }
                if let sh = mask.shadows, sh != 0 {
                    mp.shadows = Float(Double(sh) / 100.0)
                    maskFlags |= (1 << 3)
                }
                if let wh = mask.whites, wh != 0 {
                    mp.whites = Float(Double(wh) / 100.0)
                    maskFlags |= (1 << 4)
                }
                if let bl = mask.blacks, bl != 0 {
                    mp.blacks = Float(Double(bl) / 100.0)
                    maskFlags |= (1 << 5)
                }
                if let sat = mask.saturation, sat != 0 {
                    mp.saturation = Float(min(max(1.0 + Double(sat) / 100.0, 0.0), 2.0))
                    maskFlags |= (1 << 6)
                }
                if let vib = mask.vibrance, vib != 0 {
                    mp.vibrance = Float(Double(vib) / 100.0)
                    maskFlags |= (1 << 7)
                }
                if let anon = mask.anonymizer, !anon.isEmpty {
                    mp.anonymizerAmount = 1
                    mp.anonymizerBlackOut = (anon.blackOut == true) ? 1.0 : 0.0
                    maskFlags |= (1 << 8)
                    if mask.enabled {
                        anonymizerMaskIndices.insert(i)
                        if anon.blackOut != true { maskRedact[i] = anon.redactParameters }
                    }
                }
                if let temp = mask.temperature, temp != 0 {
                    mp.temperature = Float(min(max(temp / 100.0, -1.0), 1.0))
                    maskFlags |= (1 << 9)
                }
                if let tnt = mask.tint, tnt != 0 {
                    mp.tint = Float(min(max(tnt / 100.0, -1.0), 1.0))
                    maskFlags |= (1 << 10)
                }
                if let dehaze = mask.dehaze, dehaze != 0 {
                    mp.dehaze = Float(min(max(Double(dehaze) / 100.0, -1.0), 1.0))
                    maskFlags |= (1 << 11)
                }
                if let range = mask.luminanceRange?.clamped(), !range.isFullRange {
                    mp.lumMin = Float(range.minLuminance)
                    mp.lumMax = Float(range.maxLuminance)
                    mp.lumFeatherLow = Float(range.featherLow)
                    mp.lumFeatherHigh = Float(range.featherHigh)
                    mp.lumSpatialFeather = Float(range.spatialFeather)
                    maskFlags |= (1 << 12)
                    if mask.enabled, range.spatialFeather > 0.001 {
                        luminanceFeatherMasks[i] = range
                    }
                }
                mp.activeFlags = maskFlags
                maskPtr[i] = mp
            }
        }

        // Rebuild the raster alpha array (cached — only when geometry/resolution changes) so the
        // compositing kernel can sample it. Sized to the source texture, which the kernel
        // samples in source UV space. The offscreen (export) pipeline has no persistent source
        // texture, so `sourceTextureSize` is nil there and it rebuilds explicitly at the working
        // resolution in `renderOffscreenSerial` instead.
        if let texSize = sourceTextureSize {
            refreshMaskAlpha(
                maskAlphaSources,
                size: MTLSize(width: Int(texSize.width), height: Int(texSize.height), depth: 1)
            )
        }

        // Visualization precedence:
        // 1. Hover matte preview (`maskMattePreviewMaskID`) → B&W matte (mode 1)
        // 2. Persistent user overlay toggle (`maskOverlayModeOverride`: 1 = matte, 2 = forced red)
        // 3. Automatic red paint-coverage tint (mode 0, kernel hides once adjustments are active)
        if let previewID = liveState.maskMattePreviewMaskID, let idx = maskIndexByID[previewID] {
            params.maskOverlayIndex = Int32(idx)
            params.maskOverlayOpacity = 1
            params.maskOverlayMode = 1
        } else if let oid = liveState.maskOverlayMaskID, let idx = maskIndexByID[oid] {
            params.maskOverlayIndex = Int32(idx)
            if liveState.maskOverlayModeOverride == 1 {
                params.maskOverlayOpacity = 1
                params.maskOverlayMode = 1
            } else if liveState.maskOverlayModeOverride == 2 {
                params.maskOverlayOpacity = 0.5
                params.maskOverlayMode = 2
            } else {
                params.maskOverlayOpacity = 0.5
                params.maskOverlayMode = 0
            }
        } else {
            params.maskOverlayIndex = -1
            params.maskOverlayOpacity = 0
            params.maskOverlayMode = 0
        }

        // 6. HSL per-color adjustments
        if let hslBuf = hslBufferHandle.resource {
            var hslP = HSLParams()
            var hslActive = false

            if let hsl = settings.hslAdjustments, !hsl.isEmpty {
                hslActive = true
                withUnsafeMutablePointer(to: &hslP.channels) { tuplePtr in
                    let ptr = UnsafeMutableRawPointer(tuplePtr)
                        .assumingMemoryBound(to: HSLChannelParams.self)
                    func encode(_ adj: HSLColorAdjustment?, at index: Int) {
                        guard let adj, !adj.isEmpty else { return }
                        var ch = HSLChannelParams()
                        if let s = adj.saturation, s != 0 { ch.saturation = Float(s) / 100.0 }
                        if let l = adj.luminance, l != 0 { ch.luminance = Float(l) / 100.0 }
                        if let h = adj.hueShift, h != 0 { ch.hueShift = Float(h) / 100.0 * 30.0 }
                        ptr[index] = ch
                    }
                    encode(hsl.red, at: 0)
                    encode(hsl.yellow, at: 1)
                    encode(hsl.green, at: 2)
                    encode(hsl.cyan, at: 3)
                    encode(hsl.blue, at: 4)
                    encode(hsl.magenta, at: 5)
                    encode(hsl.skinTone, at: 6)
                }
            }
            hslP.activeFlags = hslActive ? 1 : 0
            let hslPtr = hslBuf.contents().bindMemory(to: HSLParams.self, capacity: 1)
            hslPtr.pointee = hslP
        }

        // 7. Watermark layers — app-only compositing, no ACR equivalent. Order-buffer slot
        // assignment happens unconditionally below (needed regardless of resolution); the
        // GPU-resident texture + geometry data is only refreshed here when a persistent source
        // texture size is already known (live preview). The offscreen/export path (no
        // persistent source texture at this point) assigns the same slots by iteration order
        // and lets `renderOffscreenSerial` call `refreshWatermarkParams` again explicitly once
        // its working resolution is known — mirroring `rebuildBrushAlpha`'s split exactly.
        let displayWatermarks = (displaySettings.watermarkLayers ?? []).filter(\.enabled)
        let activeWatermarks = Array(displayWatermarks.prefix(Self.maxWatermarks))
        activeDisplayWatermarkLayers = activeWatermarks
        params.watermarkCount = UInt32(activeWatermarks.count)
        params.watermarkFrame = cachedWatermarkFrame
        var watermarkIndexByID: [UUID: Int] = [:]
        if !activeWatermarks.isEmpty {
            if let texSize = sourceTextureSize {
                let watermarkSize = cachedWatermarkFrame == 1 && cachedWatermarkImageSize.width > 0 && cachedWatermarkImageSize.height > 0
                    ? cachedWatermarkImageSize
                    : MTLSize(width: Int(texSize.width), height: Int(texSize.height), depth: 1)
                watermarkIndexByID = refreshWatermarkParams(
                    activeWatermarks,
                    imageSize: watermarkSize
                )
            } else {
                for (i, layer) in activeWatermarks.enumerated() { watermarkIndexByID[layer.id] = i }
            }
        } else {
            refreshWatermarkParams([], imageSize: MTLSize(width: 0, height: 0, depth: 0))
        }

        // Build the processing order: interleave the global node among the masks and
        // watermark layers per the resolved layer order. Refs to disabled/overflow/missing
        // layers (absent from the index maps) are skipped; the global node is always present.
        let orderEntries = uploadLayerOrder(
            displaySettings.resolvedLayerOrder(),
            maskIndexByID: enabledMaskIndexByID,
            watermarkIndexByID: watermarkIndexByID
        )
        params.orderCount = UInt32(orderEntries.count)
        let globalAnonymizerActive = flags & (1 << 5) != 0
        let globalFilmSpatialActive = settings.filmEmulation?.hasSpatialEffects ?? false
        let globalDetailNeedsUpstreamPass = (flags & ((1 << 8) | (1 << 9))) != 0
            && orderEntries.first != EditRenderPassPlanner.globalOrderSentinel
        let overlayLuminanceFeather: LuminanceRangeMask?
        if params.maskOverlayIndex >= 0,
           Int(params.maskOverlayIndex) < activeMasksSlice.count,
           let range = activeMasksSlice[Int(params.maskOverlayIndex)].luminanceRange?.clamped(),
           !range.isFullRange,
           range.spatialFeather > 0.001 {
            overlayLuminanceFeather = range
        } else {
            overlayLuminanceFeather = nil
        }
        if globalAnonymizerActive,
           params.anonymizerBlackOut > 0.5,
           let globalIndex = orderEntries.firstIndex(of: EditRenderPassPlanner.globalOrderSentinel) {
            // Preserve the privacy guarantee of global Black Out: it is terminal and cannot
            // be lifted by a later tone curve, mask, or watermark.
            replaceRenderPassPlan(
                with: [EditRenderPass(
                    orderOffset: globalIndex,
                    orderCount: 1,
                    requiresMipmappedInput: false
                )],
                orderEntries: orderEntries,
                overlayLuminanceFeather: overlayLuminanceFeather
            )
        } else {
            replaceRenderPassPlan(
                with: EditRenderPassPlanner.makePlan(
                    orderEntries: orderEntries,
                    globalSpatialEffectsActive: globalAnonymizerActive || globalFilmSpatialActive || globalDetailNeedsUpstreamPass,
                    anonymizerMaskIndices: anonymizerMaskIndices,
                    luminanceFeatherMasks: luminanceFeatherMasks,
                    globalRedact: globalRedact,
                    maskRedact: maskRedact
                ),
                orderEntries: orderEntries,
                overlayLuminanceFeather: overlayLuminanceFeather
            )
        }

        let ptr = buffer.contents().bindMemory(to: EditParams.self, capacity: 1)
        let existing = ptr.pointee
        params.scale = existing.scale
        params.drawableSize = existing.drawableSize
        if let texSize = sourceTextureSize, texSize.width > 0, texSize.height > 0 {
            params.sourceSize = SIMD2<Float>(Float(texSize.width), Float(texSize.height))
        } else {
            params.sourceSize = existing.sourceSize
        }
        ptr.pointee = params
        ptr.pointee.gamutClipMode = liveState.gamutClipMode
        ptr.pointee.viewportOrigin = viewport.origin
        ptr.pointee.viewportSize = viewport.size
        ptr.pointee.viewportCenter = viewport.center
        ptr.pointee.viewportRotation = viewport.rotation
        ptr.pointee.cropHalfExtent = viewport.cropHalfExtent
        ptr.pointee.watermarkFrame = cachedWatermarkFrame

        // Mirror params to the clean-feed pipeline so the second display tracks the
        // edit live. The mirror computes against its OWN cached viewport, so its
        // letterboxing for the secondary display is preserved. A pinned mirror
        // (`holdMirrorParams`) keeps its redacted settings instead.
        if liveState.heldMirrorSettings == nil {
            mirror?.updateParams(settings)
        }
        liveState.onParamsChanged?()

        let elapsed = ContinuousClock.now - start
        if elapsed > .milliseconds(1) {
            metalPipelineLog.debug("updateParams: \(elapsed) (flags: \(flags))")
        }
    }

    /// Writes the layer-processing order into `orderBuffer` and returns the entry count.
    /// Each resolved `.global` becomes `globalOrderSentinel`; each `.mask(id)` becomes its GPU
    /// mask index via `maskIndexByID`; each `.watermark(id)` becomes its GPU watermark-params
    /// index via `watermarkIndexByID`, flagged with `watermarkOrderFlag` so the shader can tell
    /// it apart from a plain mask index (see EditAdjustments.metal's order-buffer encoding
    /// comment). Refs with no mapping — disabled or overflow layers — are skipped. Capped at
    /// `maxOrderEntries`.
    nonisolated private func uploadLayerOrder(
        _ resolved: [LayerRef],
        maskIndexByID: [UUID: Int],
        watermarkIndexByID: [UUID: Int]
    ) -> [UInt32] {
        guard let orderBuf = orderBufferHandle.resource else { return [] }
        let ptr = orderBuf.contents().bindMemory(to: UInt32.self, capacity: Self.maxOrderEntries)
        var entries: [UInt32] = []
        entries.reserveCapacity(min(resolved.count, Self.maxOrderEntries))
        for ref in resolved where entries.count < Self.maxOrderEntries {
            let entry: UInt32
            switch ref {
            case .global:
                entry = Self.globalOrderSentinel
            case .mask(let id):
                guard let idx = maskIndexByID[id] else { continue }
                entry = UInt32(idx)
            case .watermark(let id):
                guard let idx = watermarkIndexByID[id] else { continue }
                entry = Self.watermarkOrderFlag | UInt32(idx)
            }
            ptr[entries.count] = entry
            entries.append(entry)
        }
        return entries
    }

    // MARK: - Overlay

    /// Legacy compatibility no-op: ellipse/gradient overlays are drawn in AppKit (`MaskOverlayNSView`).
    nonisolated func updateOverlayParams(geometry: EllipseMaskGeometry?, visible: Bool) {
        _ = (geometry, visible)
    }

    /// Whether the legacy Metal overlay pipeline is available (superseded by AppKit overlays).
    nonisolated var hasOverlayPipeline: Bool { false }

    /// Shared raster-alpha slice planner used by both live `updateParams` and `renderOffscreenSerial`.
    /// Resolves Resolve-style linked masks so linked layers share the exact same alpha slice as
    /// their source mask without duplicating GPU memory, and supports combined AI + Brush layers.
    nonisolated static func collectMaskAlphaSources(
        for activeMasks: [MaskAdjustment],
        allMasks: [MaskAdjustment]
    ) -> (sources: [MaskAlphaSource], sliceByShapeID: [UUID: Int]) {
        var sources: [MaskAlphaSource] = []
        var sliceByShapeID: [UUID: Int] = [:]
        for mask in activeMasks {
            if mask.colorTransform != nil || mask.isFullFrame { continue }
            let shape = mask.resolvedMaskShape(in: allMasks)
            if sliceByShapeID[shape.id] != nil { continue }
            let source: MaskAlphaSource?
            if let aiMask = shape.aiMask, aiMask.isValid {
                if let brush = shape.brush, !brush.isEmpty {
                    source = .aiWithBrush(aiMask, brush)
                } else {
                    source = .ai(aiMask)
                }
            } else if let brush = shape.brush {
                source = .brush(brush)
            } else {
                source = nil
            }
            if let source {
                sliceByShapeID[shape.id] = sources.count
                sources.append(source)
            }
        }
        return (sources, sliceByShapeID)
    }

    // MARK: - Brush Mask Rasterization (Phase 2)

    /// Whether the brush rasterization pipelines compiled.
    nonisolated var hasBrushPipeline: Bool {
        stampBrushPipelineState != nil && clearBrushAlphaPipelineState != nil
            && clearBrushRegionPipelineState != nil && compositeBrushPipelineState != nil
            && blitRasterMaskPipelineState != nil
    }

    /// The pixel bounding box (originX, originY, width, height) a stroke's dabs cover, clipped to
    /// `size`, or nil if empty. Used to bound the per-stroke clear/composite dispatches so cost is
    /// the painted area, not the whole slice.
    nonisolated private static func dabsBoundingBox(
        _ dabs: [BrushDab],
        normalizedRadius: Double,
        size: MTLSize
    ) -> (Int, Int, Int, Int)? {
        let nominalRadius = Double(brushRadiusPixels(normalized: normalizedRadius, size: size))
        guard nominalRadius > 0, !dabs.isEmpty else { return nil }
        var minX = Double.greatestFiniteMagnitude, minY = Double.greatestFiniteMagnitude
        var maxX = -Double.greatestFiniteMagnitude, maxY = -Double.greatestFiniteMagnitude
        for dab in dabs {
            let cx = dab.x * Double(size.width), cy = dab.y * Double(size.height)
            let outerRadius = BrushDabProfile.outerRadius(
                nominalRadius: nominalRadius,
                hardness: dab.hardness
            )
            minX = min(minX, cx - outerRadius); minY = min(minY, cy - outerRadius)
            maxX = max(maxX, cx + outerRadius); maxY = max(maxY, cy + outerRadius)
        }
        let x0 = BrushDabProfile.clampedPixelEdge(minX.rounded(.down), limit: size.width)
        let y0 = BrushDabProfile.clampedPixelEdge(minY.rounded(.down), limit: size.height)
        let x1 = BrushDabProfile.clampedPixelEdge(maxX.rounded(.up), limit: size.width)
        let y1 = BrushDabProfile.clampedPixelEdge(maxY.rounded(.up), limit: size.height)
        guard x1 > x0, y1 > y0 else { return nil }
        return (x0, y0, x1 - x0, y1 - y0)
    }

    nonisolated private static func strokeBoundingBox(_ stroke: BrushStroke, size: MTLSize) -> (Int, Int, Int, Int)? {
        dabsBoundingBox(stroke.dabs, normalizedRadius: stroke.radius, size: size)
    }

    /// Whether a stroke should accumulate via the smooth odds-sum envelope (C∞ concave corners)
    /// rather than hard per-dab `max`. Applies to all soft strokes with uniform flow.
    nonisolated private static func usesSmoothOddsEnvelope(_ stroke: BrushStroke, size: MTLSize) -> Bool {
        guard let first = stroke.dabs.first else { return false }
        let radiusPx = Double(brushRadiusPixels(normalized: stroke.radius, size: size))
        guard radiusPx > 0 else { return false }
        let firstSoftness = BrushDabProfile.softnessRadius(nominalRadius: radiusPx, hardness: first.hardness)
        guard firstSoftness > BrushDabProfile.minimumAntialiasRadiusPixels else { return false }
        for dab in stroke.dabs.dropFirst() {
            if abs(dab.flow - first.flow) > 1e-4 { return false }
            let softness = BrushDabProfile.softnessRadius(nominalRadius: radiusPx, hardness: dab.hardness)
            if softness <= BrushDabProfile.minimumAntialiasRadiusPixels { return false }
        }
        return true
    }

    /// Computes symmetric arc-length + endpoint-cap dab weights for smooth odds-sum
    /// accumulation. Passing `previousDab` produces incremental deltas (replacing the prior
    /// batch's provisional 0.5 end cap with the connecting segment weight) so live painting
    /// stays bit-for-bit aligned with a full stroke rebuild.
    nonisolated private static func weightedOddsDabs(
        for stroke: BrushStroke,
        previousDab: BrushDab?,
        size: MTLSize
    ) -> [(dab: BrushDab, weight: Float)] {
        let dabs = stroke.dabs
        let radiusPx = Double(brushRadiusPixels(normalized: stroke.radius, size: size))
        guard !dabs.isEmpty, radiusPx > 0 else { return [] }

        func segmentWeight(from a: BrushDab, to b: BrushDab) -> Float {
            let dx = (b.x - a.x) * Double(size.width)
            let dy = (b.y - a.y) * Double(size.height)
            let ds = hypot(dx, dy)
            guard ds > 0 else { return 0 }
            let h = min(max(0.5 * (a.hardness + b.hardness), 0), 1)
            let softness = BrushDabProfile.softnessRadius(nominalRadius: radiusPx, hardness: h)
            let normLen = max(sqrt(radiusPx * softness) * (1.716 - 0.189 * h), 1.0)
            return Float(min(ds / normLen, 1.0))
        }

        if let prev = previousDab {
            let firstSeg = segmentWeight(from: prev, to: dabs[0])
            let prevDelta: Float = -0.5 + 0.5 * firstSeg
            var weights = Array(repeating: Float(0), count: dabs.count)
            weights[0] += 0.5 * firstSeg
            weights[dabs.count - 1] += 0.5
            for i in 1..<dabs.count {
                let seg = segmentWeight(from: dabs[i - 1], to: dabs[i])
                weights[i - 1] += 0.5 * seg
                weights[i] += 0.5 * seg
            }
            var result: [(dab: BrushDab, weight: Float)] = []
            result.reserveCapacity(dabs.count + 1)
            if abs(prevDelta) > 1e-6 {
                result.append((prev, prevDelta))
            }
            for i in 0..<dabs.count where abs(weights[i]) > 1e-6 {
                result.append((dabs[i], weights[i]))
            }
            return result
        }

        if dabs.count == 1 {
            return [(dabs[0], 1.0)]
        }

        var weights = Array(repeating: Float(0), count: dabs.count)
        weights[0] += 0.5
        weights[dabs.count - 1] += 0.5
        for i in 1..<dabs.count {
            let seg = segmentWeight(from: dabs[i - 1], to: dabs[i])
            weights[i - 1] += 0.5 * seg
            weights[i] += 0.5 * seg
        }
        return zip(dabs, weights).compactMap { dab, weight in
            abs(weight) > 1e-6 ? (dab, weight) : nil
        }
    }

    /// Converts a normalized brush radius (ACR `Radius`) into the nominal 50%-coverage radius
    /// in pixels for a texture of the given dimensions. The normalization reference is the long edge — self-consistent with
    /// `anonymizerBlockSize` and the other long-edge-relative sizing in the pipeline, which is
    /// what makes a stroke rebuild identically into a 1500px preview or a 9000px export texture.
    /// The absolute scale vs. Lightroom's own brush-size display is one of the two constants
    /// flagged for the Phase 6 calibration pass.
    /// Returns 0 (which every caller treats as "skip this stroke") when the sidecar radius scales
    /// to a non-finite pixel radius, so a corrupt `Radius` can't feed infinity into the shader.
    nonisolated static func brushRadiusPixels(normalized radius: Double, size: MTLSize) -> Float {
        let longEdge = Double(max(size.width, size.height))
        let pixels = Float(radius * longEdge)
        return pixels.isFinite ? pixels : 0
    }

    /// Encodes the compact source texture for a refined AI matte into `commandBuffer`. Levels are
    /// applied before blur: the endpoints first clean/fill Vision confidence values, then Gaussian
    /// blur softens the resulting contour. The Core Image graph reads the cached decoded matte and
    /// renders into a GPU texture, so a refine-slider tick costs no PNG decode or CPU readback.
    /// Processing remains at the stored mask's ≤1024 px resolution, so export only pays the
    /// existing one-sample scaling blit rather than a full-resolution blur. The result is
    /// written as R8, matching the quantization of the persisted matte.
    nonisolated private func encodeRefinedAIMask(
        _ mask: AIMaskGeometry,
        matte: MTLTexture,
        into commandBuffer: MTLCommandBuffer
    ) -> MTLTexture? {
        guard var image = CIImage(mtlTexture: matte, options: [.colorSpace: NSNull()]) else {
            return nil
        }
        let extent = image.extent.integral
        let width = Int(extent.width)
        let height = Int(extent.height)
        guard width > 0, height > 0 else { return nil }
        // `CIImage(mtlTexture:)` reads row 0 as the bottom of the image, but the Metal destination
        // below writes it as the top; flip once up front or the refined matte lands upside down.
        // Levels and the Gaussian blur are symmetric, so where the flip happens is immaterial.
        image = image.transformed(by: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: extent.minY + extent.maxY))

        let black = mask.resolvedBlackPoint
        let white = max(mask.resolvedWhitePoint, black + 0.01)
        if black > 0.000001 || white < 0.999999 {
            let scale = CGFloat(1 / (white - black))
            let bias = CGFloat(-black) * scale
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: scale, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: scale, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: scale, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 0),
            ]).cropped(to: extent)
        }

        let blurPixels = CGFloat(mask.resolvedBlurRadius) * max(extent.width, extent.height)
        if blurPixels > 0.01 {
            image = image.applyingFilter("CIGaussianBlur", parameters: [
                kCIInputRadiusKey: blurPixels,
            ]).cropped(to: extent)
        }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }

        // No colour space means no colour matching, as with the persisted confidence values.
        let destination = CIRenderDestination(
            width: width,
            height: height,
            pixelFormat: .r8Unorm,
            commandBuffer: commandBuffer,
            mtlTextureProvider: { texture }
        )
        destination.colorSpace = nil
        do {
            try ciContext.startTask(
                toRender: image,
                from: extent,
                to: destination,
                at: .zero
            )
        } catch {
            return nil
        }
        return texture
    }

    /// (Re)builds the shared raster alpha texture from brush strokes and AI matte PNGs, one array
    /// slice per raster mask. Brush dabs are stamped at the target resolution; AI masks are
    /// linearly scaled on-GPU from their compact persisted resolution. Not per-frame: callers use
    /// the cached wrapper below on geometry/resolution changes only. Waits for the GPU, so the
    /// returned texture can be read back directly.
    @discardableResult
    nonisolated func rebuildMaskAlpha(
        _ sources: [MaskAlphaSource],
        size: MTLSize,
        waitForCompletion: Bool = true
    ) -> MTLTexture? {
        preconditionOnStateExecutor()
        return encodeMaskAlpha(
            sources,
            size: size,
            onlyAILayers: nil,
            waitForCompletion: waitForCompletion
        )
    }

    /// Shared body of the full rebuild and the AI-refinement fast path. With `onlyAILayers`, the
    /// existing alpha array is kept and only those AI slices are re-blitted (the blit writes every
    /// pixel of its slice, so no clear is needed); brush slices are not re-stamped. That path
    /// does not wait: every reader of the alpha array is later GPU work on this same queue.
    /// Returns nil from the fast path when it cannot apply, so the caller rebuilds in full.
    nonisolated private func encodeMaskAlpha(
        _ sources: [MaskAlphaSource],
        size: MTLSize,
        onlyAILayers: Set<Int>?,
        waitForCompletion: Bool = true
    ) -> MTLTexture? {
        guard let stampState = stampBrushPipelineState,
              let clearState = clearBrushAlphaPipelineState,
              let clearRegionState = clearBrushRegionPipelineState,
              let compositeState = compositeBrushPipelineState,
              let blitState = blitRasterMaskPipelineState,
              !sources.isEmpty, size.width > 0, size.height > 0 else {
            // Drop the full-resolution envelope scratch with the alpha array; it is lazily
            // re-created on the next raster-mask rebuild.
            updateBrushRasterState {
                $0.alphaTexture = nil
                $0.envelopeScratch = nil
                $0.liveStrokeBase = nil
                $0.liveStrokeLayer = nil
                $0.liveStrokeLastDab = nil
                $0.liveStrokeUsesOdds = nil
            }
            updateRenderScratchState { $0.aiMaskTextures = [] }
            return nil
        }
        let layers = min(sources.count, Self.maxMaskBufferSlots)
        let rasterState = brushRasterStateSnapshot()

        if let onlyAILayers {
            guard let existing = rasterState.alphaTexture,
                  existing.width == size.width, existing.height == size.height,
                  existing.arrayLength == layers,
                  let commandBuffer = commandQueue.makeCommandBuffer() else { return nil }
            var layerSources: [(layer: Int, texture: MTLTexture)] = []
            for layer in onlyAILayers.sorted() where layer < layers {
                guard case .ai(let mask) = sources[layer],
                      let texture = preparedAIMaskTexture(mask, into: commandBuffer) else { return nil }
                layerSources.append((layer, texture))
            }
            guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return nil }
            for (layer, texture) in layerSources {
                guard case .ai(let mask) = sources[layer] else { continue }
                encodeAIMaskBlit(mask, source: texture, target: existing, layer: layer, state: blitState, into: encoder)
            }
            encoder.endEncoding()
            commandBuffer.commit()
            pruneAIMaskTextures(keepingMattesOf: sources.prefix(layers))
            return existing
        }

        // Lazily (re)allocate only when the slice count or resolution changes; otherwise reuse
        // the existing texture and just re-clear + re-stamp into it.
        let tex: MTLTexture
        if let existing = rasterState.alphaTexture,
           existing.width == size.width, existing.height == size.height,
           existing.arrayLength == layers {
            tex = existing
        } else {
            let desc = MTLTextureDescriptor()
            desc.textureType = .type2DArray
            desc.pixelFormat = .r16Float
            desc.width = size.width
            desc.height = size.height
            desc.arrayLength = layers
            desc.usage = [.shaderRead, .shaderWrite]
            desc.storageMode = .shared
            guard let newTex = device.makeTexture(descriptor: desc) else {
                brushAlphaTexture = nil
                return nil
            }
            tex = newTex
        }

        // Single-slice envelope scratch, reused across strokes; (re)allocated to match `size`.
        let scratch: MTLTexture
        if let existing = rasterState.envelopeScratch,
           existing.width == size.width, existing.height == size.height {
            scratch = existing
        } else {
            let desc = MTLTextureDescriptor()
            desc.textureType = .type2DArray
            desc.pixelFormat = .r16Float
            desc.width = size.width
            desc.height = size.height
            desc.arrayLength = 1
            desc.usage = [.shaderRead, .shaderWrite]
            desc.storageMode = .shared
            guard let newScratch = device.makeTexture(descriptor: desc) else { return nil }
            scratch = newScratch
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return nil }
        // Refined mattes are Core Image renders into the same command buffer, so they must be
        // encoded before the compute encoder opens; command-buffer order then sequences them
        // ahead of the blits that sample them.
        var aiLayerTextures: [Int: MTLTexture] = [:]
        for (layer, source) in sources.prefix(layers).enumerated() {
            guard let mask = source.aiMask else { continue }
            aiLayerTextures[layer] = preparedAIMaskTexture(mask, into: commandBuffer)
        }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return nil }

        // Clear every slice first. The default serial-dispatch encoder inserts a barrier between
        // dispatches, so the clear completes before the first stamp reads the alpha.
        encoder.setComputePipelineState(clearState)
        encoder.setTexture(tex, index: 0)
        encoder.dispatchThreads(
            MTLSize(width: size.width, height: size.height, depth: layers),
            threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1)
        )

        // Per stroke: build its coverage envelope in the scratch (dabs max-blended, so within a
        // stroke it's a flat cap at the stroke's flow), then source-over composite it into the
        // mask's slice — so separate strokes ACCUMULATE (clicking the same spot builds up) rather
        // than clamping at one stroke's flow. Bounded to each stroke's bbox to keep cost local.
        let stampTG = MTLSize(width: 16, height: 16, depth: 1)
        func encodeBrushStrokes(_ mask: BrushMaskGeometry, layer: Int) {
            for stroke in mask.strokes {
                guard let (bx, by, bw, bh) = Self.strokeBoundingBox(stroke, size: size) else { continue }
                var origin = SIMD2<UInt32>(UInt32(bx), UInt32(by))
                let bbox = MTLSize(width: bw, height: bh, depth: 1)
                let useOdds = Self.usesSmoothOddsEnvelope(stroke, size: size)

                // 1. Clear the scratch over this stroke's bbox.
                encoder.setComputePipelineState(clearRegionState)
                encoder.setTexture(scratch, index: 0)
                encoder.setBytes(&origin, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 0)
                encoder.dispatchThreads(bbox, threadsPerThreadgroup: stampTG)

                // 2. Stamp the stroke's dabs into scratch slice 0 (smooth odds-sum for soft
                //    strokes so concave turns never crease; hard max envelope for hard strokes).
                encoder.setComputePipelineState(stampState)
                encoder.setTexture(scratch, index: 0)
                if useOdds {
                    let weighted = Self.weightedOddsDabs(for: stroke, previousDab: nil, size: size)
                    Self.encodeWeightedOddsDabs(
                        weighted,
                        normalizedRadius: stroke.radius,
                        density: Float(stroke.density),
                        layer: 0,
                        size: size,
                        into: encoder
                    )
                } else {
                    Self.encodeStroke(stroke, layer: 0, size: size, forceAdd: true, into: encoder)
                }

                // 3. Source-over (or multiplicative-erase) composite scratch → alpha slice.
                encoder.setComputePipelineState(compositeState)
                encoder.setTexture(tex, index: 0)
                encoder.setTexture(scratch, index: 1)
                var cp = BrushCompositeParams(
                    layer: UInt32(layer),
                    erase: stroke.erase ? 1 : 0,
                    originPx: origin,
                    flow: Float(stroke.dabs.first?.flow ?? 1.0),
                    density: Float(stroke.density),
                    useOddsEnvelope: useOdds ? 1 : 0
                )
                encoder.setBytes(&cp, length: MemoryLayout<BrushCompositeParams>.stride, index: 0)
                encoder.dispatchThreads(bbox, threadsPerThreadgroup: stampTG)
            }
        }
        for (layer, source) in sources.prefix(layers).enumerated() {
            switch source {
            case .ai(let mask):
                // The command buffer retains each source texture through completion.
                guard let sourceTexture = aiLayerTextures[layer] else { continue }
                encodeAIMaskBlit(mask, source: sourceTexture, target: tex, layer: layer, state: blitState, into: encoder)

            case .brush(let mask):
                encodeBrushStrokes(mask, layer: layer)

            case .aiWithBrush(let aiMask, let brushMask):
                if let sourceTexture = aiLayerTextures[layer] {
                    encodeAIMaskBlit(aiMask, source: sourceTexture, target: tex, layer: layer, state: blitState, into: encoder)
                }
                encodeBrushStrokes(brushMask, layer: layer)
            }
        }

        encoder.endEncoding()
        commandBuffer.commit()
        if waitForCompletion {
            commandBuffer.waitUntilCompleted()
        }
        updateBrushRasterState {
            $0.alphaTexture = tex
            $0.envelopeScratch = scratch
            $0.liveStrokeLayer = nil
            $0.liveStrokeLastDab = nil
            $0.liveStrokeUsesOdds = nil
        }
        pruneAIMaskTextures(keepingMattesOf: sources.prefix(layers))
        return tex
    }

    /// The texture a raster AI slice is blitted from: the cached decoded matte, or, when the
    /// mask has levels/blur, a refined copy encoded into `commandBuffer` from that matte.
    nonisolated private func preparedAIMaskTexture(
        _ mask: AIMaskGeometry,
        into commandBuffer: MTLCommandBuffer
    ) -> MTLTexture? {
        guard mask.isValid, let matte = aiMaskSourceTexture(mask, key: AIMaskTextureKey(mask)) else {
            return nil
        }
        guard mask.hasRefinements else { return matte }
        return encodeRefinedAIMask(mask, matte: matte, into: commandBuffer)
    }

    nonisolated private func encodeAIMaskBlit(
        _ mask: AIMaskGeometry,
        source: MTLTexture,
        target: MTLTexture,
        layer: Int,
        state: MTLComputePipelineState,
        into encoder: MTLComputeCommandEncoder
    ) {
        encoder.setComputePipelineState(state)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(target, index: 1)
        var params = RasterMaskBlitParams(
            layer: UInt32(layer),
            rotationSteps: UInt32(ImageFile.rotationDelta(
                from: mask.sourceOrientation,
                to: mask.displayOrientation
            ))
        )
        encoder.setBytes(&params, length: MemoryLayout<RasterMaskBlitParams>.stride, index: 0)
        encoder.dispatchThreads(
            MTLSize(width: target.width, height: target.height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
        )
    }

    /// Keeps only the mattes still referenced by a raster slice, so deleted/replaced AI masks
    /// don't linger.
    nonisolated private func pruneAIMaskTextures(keepingMattesOf sources: ArraySlice<MaskAlphaSource>) {
        let usedKeys = sources.compactMap { source -> AIMaskTextureKey? in
            guard let mask = source.aiMask, mask.isValid else { return nil }
            return AIMaskTextureKey(mask)
        }
        updateRenderScratchState { state in
            state.aiMaskTextures.removeAll { entry in !usedKeys.contains(entry.key) }
        }
    }

    /// Returns the decoded source texture for an AI matte, decoding its PNG only when this matte
    /// has not been decoded before. Brush strokes rebuild the shared raster alpha on every commit
    /// and refine sliders re-render it per tick; without this each one re-decoded every AI PNG.
    /// Cached textures are read-only after creation, so reuse across command buffers is safe.
    nonisolated private func aiMaskSourceTexture(_ mask: AIMaskGeometry, key: AIMaskTextureKey) -> MTLTexture? {
        if let cached = executorOwnedRenderScratchStateSnapshot().aiMaskTextures
            .first(where: { $0.key == key })?.texture {
            return cached
        }
        guard let texture = (try? MTKTextureLoader(device: device).newTexture(
            data: mask.pngData,
            options: [
                .SRGB: false,
                .origin: MTKTextureLoader.Origin.topLeft,
                .textureUsage: MTLTextureUsage.shaderRead.rawValue,
            ]
        )) else { return nil }
        let cachesTexture = cachesAIMaskTextures
        updateRenderScratchState { state in
            state.aiMaskTextureDecodeCount += 1
            if cachesTexture {
                state.aiMaskTextures.append((key: key, texture: texture))
            }
        }
        return texture
    }

    nonisolated private func executorOwnedRenderScratchStateSnapshot() -> ExecutorOwnedRenderScratchState.Storage {
        preconditionOnStateExecutor()
        return executorOwnedRenderScratchState.snapshot()
    }

    /// Test/backward-compatible brush-only entry point. Production rendering uses
    /// `rebuildMaskAlpha` so brush and AI masks preserve one shared slice order.
    @discardableResult
    nonisolated func rebuildBrushAlpha(_ brushMasks: [BrushMaskGeometry], size: MTLSize) -> MTLTexture? {
        rebuildMaskAlpha(brushMasks.map(MaskAlphaSource.brush), size: size)
    }

    /// Encodes one stroke's dabs as `stampBrush` dispatches into `encoder` (which must already
    /// have the stamp pipeline state + target texture bound), each bounded to that dab's bounding
    /// box. `forceAdd` stamps a plain max envelope (used to build the per-stroke scratch, where
    /// erase is applied by the composite step instead). Shared by the full rebuild and the
    /// incremental live-paint path.
    nonisolated private static func encodeStroke(
        _ stroke: BrushStroke, layer: Int, size: MTLSize, forceAdd: Bool = false,
        into encoder: MTLComputeCommandEncoder
    ) {
        let radiusPx = brushRadiusPixels(normalized: stroke.radius, size: size)
        guard radiusPx > 0 else { return }
        let density = Float(stroke.density)
        let erase: UInt32 = (forceAdd || !stroke.erase) ? 0 : 1
        let stampTG = MTLSize(width: 16, height: 16, depth: 1)
        for dab in stroke.dabs {
            let cx = Double(dab.x) * Double(size.width)
            let cy = Double(dab.y) * Double(size.height)
            let outerRadius = BrushDabProfile.outerRadius(
                nominalRadius: Double(radiusPx),
                hardness: dab.hardness
            )
            let minX = BrushDabProfile.clampedPixelEdge((cx - outerRadius).rounded(.down), limit: size.width)
            let minY = BrushDabProfile.clampedPixelEdge((cy - outerRadius).rounded(.down), limit: size.height)
            let maxX = BrushDabProfile.clampedPixelEdge((cx + outerRadius).rounded(.up), limit: size.width)
            let maxY = BrushDabProfile.clampedPixelEdge((cy + outerRadius).rounded(.up), limit: size.height)
            let boxW = maxX - minX
            let boxH = maxY - minY
            guard boxW > 0, boxH > 0 else { continue }
            var p = BrushDabParams()
            p.center = SIMD2<Float>(Float(dab.x), Float(dab.y))
            p.radiusPx = radiusPx
            p.hardness = Float(dab.hardness)
            p.flow = Float(dab.flow)
            p.density = density
            p.erase = erase
            p.layer = UInt32(layer)
            p.originPx = SIMD2<UInt32>(UInt32(minX), UInt32(minY))
            p.weight = 1.0
            p.accumulateMode = 0
            encoder.setBytes(&p, length: MemoryLayout<BrushDabParams>.stride, index: 0)
            encoder.dispatchThreads(
                MTLSize(width: boxW, height: boxH, depth: 1),
                threadsPerThreadgroup: stampTG
            )
        }
    }

    nonisolated private static func encodeWeightedOddsDabs(
        _ weightedDabs: [(dab: BrushDab, weight: Float)],
        normalizedRadius: Double,
        density: Float,
        layer: Int,
        size: MTLSize,
        into encoder: MTLComputeCommandEncoder
    ) {
        let radiusPx = brushRadiusPixels(normalized: normalizedRadius, size: size)
        guard radiusPx > 0 else { return }
        let stampTG = MTLSize(width: 16, height: 16, depth: 1)
        for (dab, weight) in weightedDabs {
            let cx = Double(dab.x) * Double(size.width)
            let cy = Double(dab.y) * Double(size.height)
            let outerRadius = BrushDabProfile.outerRadius(
                nominalRadius: Double(radiusPx),
                hardness: dab.hardness
            )
            let minX = BrushDabProfile.clampedPixelEdge((cx - outerRadius).rounded(.down), limit: size.width)
            let minY = BrushDabProfile.clampedPixelEdge((cy - outerRadius).rounded(.down), limit: size.height)
            let maxX = BrushDabProfile.clampedPixelEdge((cx + outerRadius).rounded(.up), limit: size.width)
            let maxY = BrushDabProfile.clampedPixelEdge((cy + outerRadius).rounded(.up), limit: size.height)
            let boxW = maxX - minX
            let boxH = maxY - minY
            guard boxW > 0, boxH > 0 else { continue }
            var p = BrushDabParams()
            p.center = SIMD2<Float>(Float(dab.x), Float(dab.y))
            p.radiusPx = radiusPx
            p.hardness = Float(dab.hardness)
            p.flow = Float(dab.flow)
            p.density = density
            p.erase = 0
            p.layer = UInt32(layer)
            p.originPx = SIMD2<UInt32>(UInt32(minX), UInt32(minY))
            p.weight = weight
            p.accumulateMode = 1
            encoder.setBytes(&p, length: MemoryLayout<BrushDabParams>.stride, index: 0)
            encoder.dispatchThreads(
                MTLSize(width: boxW, height: boxH, depth: 1),
                threadsPerThreadgroup: stampTG
            )
        }
    }

    /// Snapshots `brushAlphaTexture[layer]` and zeros `envelopeScratch` so subsequent
    /// `stampBrushStroke` calls during the drag composite with the exact same source-over /
    /// multiplicative-erase math as `rebuildMaskAlpha` (eliminating any jump on mouseUp).
    @discardableResult
    nonisolated func beginLiveBrushStroke(layer: Int) -> Bool {
        preconditionOnStateExecutor()
        guard let tex = brushAlphaTexture,
              let clearState = clearBrushAlphaPipelineState,
              layer >= 0, layer < tex.arrayLength else { return false }
        let rasterState = brushRasterStateSnapshot()
        let size = MTLSize(width: tex.width, height: tex.height, depth: 1)

        func makeSingleSlice() -> MTLTexture? {
            let desc = MTLTextureDescriptor()
            desc.textureType = .type2DArray
            desc.pixelFormat = .r16Float
            desc.width = size.width
            desc.height = size.height
            desc.arrayLength = 1
            desc.usage = [.shaderRead, .shaderWrite]
            desc.storageMode = .shared
            return device.makeTexture(descriptor: desc)
        }

        let base: MTLTexture
        if let existing = rasterState.liveStrokeBase,
           existing.width == size.width, existing.height == size.height {
            base = existing
        } else {
            guard let created = makeSingleSlice() else { return false }
            base = created
        }

        let scratch: MTLTexture
        if let existing = rasterState.envelopeScratch,
           existing.width == size.width, existing.height == size.height {
            scratch = existing
        } else {
            guard let created = makeSingleSlice() else { return false }
            scratch = created
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let blit = commandBuffer.makeBlitCommandEncoder() else { return false }
        blit.copy(
            from: tex,
            sourceSlice: layer,
            sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: size,
            to: base,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        blit.endEncoding()

        guard let compute = commandBuffer.makeComputeCommandEncoder() else { return false }
        compute.setComputePipelineState(clearState)
        compute.setTexture(scratch, index: 0)
        compute.dispatchThreads(
            MTLSize(width: size.width, height: size.height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1)
        )
        compute.endEncoding()
        commandBuffer.commit()

        updateBrushRasterState {
            $0.liveStrokeBase = base
            $0.envelopeScratch = scratch
            $0.liveStrokeLayer = layer
            $0.liveStrokeLastDab = nil
            $0.liveStrokeUsesOdds = nil
        }
        return true
    }

    nonisolated func endLiveBrushStroke() {
        preconditionOnStateExecutor()
        updateBrushRasterState {
            $0.liveStrokeLayer = nil
            $0.liveStrokeLastDab = nil
            $0.liveStrokeUsesOdds = nil
        }
    }

    /// Live-paint entry: stamps `stroke`'s dabs into an EXISTING slice of `brushAlphaTexture`
    /// without a clear/rebuild, for immediate feedback while the user drags. When
    /// `beginLiveBrushStroke(layer:)` was called on mouse-down, stamps into the stroke envelope
    /// and composites over the pre-stroke base snapshot so live feedback matches commit
    /// identically (even for flow < 1 and soft-edge erase). Falls back to direct stamping when
    /// called standalone (e.g. unit tests).
    @discardableResult
    nonisolated func stampBrushStroke(_ stroke: BrushStroke, layer: Int) -> Bool {
        preconditionOnStateExecutor()
        let rasterState = brushRasterStateSnapshot()
        guard let stampState = stampBrushPipelineState,
              let tex = rasterState.alphaTexture,
              layer >= 0, layer < tex.arrayLength,
              !stroke.dabs.isEmpty,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else { return false }
        let size = MTLSize(width: tex.width, height: tex.height, depth: 1)
        if rasterState.liveStrokeLayer == layer,
           let base = rasterState.liveStrokeBase,
           let scratch = rasterState.envelopeScratch,
           let compositeFromBaseState = compositeBrushFromBasePipelineState,
           base.width == size.width, base.height == size.height,
           scratch.width == size.width, scratch.height == size.height {
            let useOdds = rasterState.liveStrokeUsesOdds ?? Self.usesSmoothOddsEnvelope(stroke, size: size)
            let weighted = useOdds
                ? Self.weightedOddsDabs(for: stroke, previousDab: rasterState.liveStrokeLastDab, size: size)
                : []
            let affectedDabs = useOdds ? weighted.map(\.dab) : stroke.dabs
            guard let (bx, by, bw, bh) = Self.dabsBoundingBox(
                affectedDabs,
                normalizedRadius: stroke.radius,
                size: size
            ) else {
                encoder.endEncoding()
                return false
            }

            // 1. Accumulate the active stroke's envelope into scratch slice 0.
            encoder.setComputePipelineState(stampState)
            encoder.setTexture(scratch, index: 0)
            if useOdds {
                Self.encodeWeightedOddsDabs(
                    weighted,
                    normalizedRadius: stroke.radius,
                    density: Float(stroke.density),
                    layer: 0,
                    size: size,
                    into: encoder
                )
            } else {
                Self.encodeStroke(stroke, layer: 0, size: size, forceAdd: true, into: encoder)
            }

            // 2. Composite base + scratch -> alpha[layer] over this batch's affected bbox.
            encoder.setComputePipelineState(compositeFromBaseState)
            encoder.setTexture(tex, index: 0)
            encoder.setTexture(base, index: 1)
            encoder.setTexture(scratch, index: 2)
            var cp = BrushCompositeParams(
                layer: UInt32(layer),
                erase: stroke.erase ? 1 : 0,
                originPx: SIMD2<UInt32>(UInt32(bx), UInt32(by)),
                flow: Float(stroke.dabs.first?.flow ?? 1.0),
                density: Float(stroke.density),
                useOddsEnvelope: useOdds ? 1 : 0
            )
            encoder.setBytes(&cp, length: MemoryLayout<BrushCompositeParams>.stride, index: 0)
            encoder.dispatchThreads(
                MTLSize(width: bw, height: bh, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
            )
            updateBrushRasterState {
                $0.liveStrokeLastDab = stroke.dabs.last
                $0.liveStrokeUsesOdds = useOdds
            }
        } else {
            encoder.setComputePipelineState(stampState)
            encoder.setTexture(tex, index: 0)
            Self.encodeStroke(stroke, layer: layer, size: size, into: encoder)
        }
        encoder.endEncoding()
        // No wait: this runs on the main thread per drag event, and every reader/writer of the
        // alpha texture (live frames, rebuilds) is GPU work on this same queue, so it's ordered.
        commandBuffer.commit()
        return true
    }

    /// Blocks until all work already committed to the command queue has finished, so a CPU
    /// read (tests) sees the result of a non-blocking call like `stampBrushStroke`.
    nonisolated func waitForCommittedGPUWork() {
        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
    }

    /// Frees the brush alpha texture (e.g. when the last brush mask is removed).
    nonisolated func clearBrushAlpha() {
        preconditionOnStateExecutor()
        updateBrushRasterState {
            $0.alphaTexture = nil
            $0.envelopeScratch = nil
            $0.liveStrokeBase = nil
            $0.liveStrokeLayer = nil
            $0.lastBuiltSources = []
            $0.lastBuiltSize = MTLSize(width: 0, height: 0, depth: 0)
        }
    }

    /// Cached wrapper around `rebuildMaskAlpha` for the live path: a full-resolution rebuild is
    /// skipped on unrelated tonal slider changes.
    nonisolated func refreshMaskAlpha(_ sources: [MaskAlphaSource], size: MTLSize) {
        preconditionOnStateExecutor()
        let rasterState = brushRasterStateSnapshot()
        guard !sources.isEmpty else {
            if rasterState.alphaTexture != nil { clearBrushAlpha() }
            return
        }
        if rasterState.alphaTexture != nil,
           sources.count == rasterState.lastBuiltSources.count,
           size.width == rasterState.lastBuiltSize.width,
           size.height == rasterState.lastBuiltSize.height,
           let changedAILayers = Self.changedAIMaskLayers(sources, from: rasterState.lastBuiltSources) {
            if changedAILayers.isEmpty { return }
            // A refine-slider tick (or a re-run matte) changes only AI slices: re-blit those
            // without re-stamping every brush stroke or blocking on the GPU.
            if encodeMaskAlpha(sources, size: size, onlyAILayers: changedAILayers) != nil {
                updateBrushRasterState { $0.lastBuiltSources = sources }
                return
            }
        }
        rebuildMaskAlpha(sources, size: size, waitForCompletion: false)
        updateBrushRasterState {
            $0.lastBuiltSources = sources
            $0.lastBuiltSize = size
        }
    }

    /// Layers whose AI matte changed between two same-length source lists, or nil when any brush
    /// slice changed or a slice switched kind (those need the full rebuild).
    nonisolated private static func changedAIMaskLayers(
        _ sources: [MaskAlphaSource],
        from previous: [MaskAlphaSource]
    ) -> Set<Int>? {
        var changed = Set<Int>()
        for (layer, (source, old)) in zip(sources, previous).enumerated() where source != old {
            guard case .ai = source, case .ai = old else { return nil }
            changed.insert(layer)
        }
        return changed
    }

    /// Brush-only compatibility wrapper retained for focused rasterization tests and live-paint
    /// call sites that intentionally deal only in brush geometry.
    nonisolated func refreshBrushAlpha(_ brushMasks: [BrushMaskGeometry], size: MTLSize) {
        preconditionOnStateExecutor()
        refreshMaskAlpha(brushMasks.map(MaskAlphaSource.brush), size: size)
    }

    // MARK: - Watermark textures

    /// Longest side a watermark texture slice may have. Metal's 2D-array limit is 16384; a
    /// synced or imported PNG beyond that would fail `makeTexture` (and assert under API
    /// validation) and needs a multi-GB decode context, so larger art is downscaled on decode.
    nonisolated static let maximumWatermarkTextureSide = 8192

    nonisolated private static func watermarkImage(from source: CGImageSource) -> CGImage? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (properties?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let height = (properties?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        guard max(width, height) > maximumWatermarkTextureSide else {
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumWatermarkTextureSide,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// (Re)builds the deduped-by-asset watermark texture array from `assetIDs` (which may
    /// contain duplicates — several layers can reference the same library asset). Reads each
    /// asset's PNG directly off disk via `WatermarkStore.resolvedImageURL`/`CloudCoordinatedIO`
    /// — NOT through `WatermarkStore.shared`'s actor-isolated `assets` list — so this is safe to
    /// call from the offscreen (background-queue) export path as well as the live main-thread
    /// path. Decodes with `CGContext` using a Y-flip so row 0 lands at the texture's v=0 (top),
    /// matching this pipeline's UV convention; premultiplied alpha throughout (see
    /// `applyWatermark` in EditAdjustments.metal), since `CGContext` bitmap targets require it.
    /// Cached against `lastBuiltWatermarkAssetIDs` — a position/size/opacity-only change (the
    /// common case while dragging a slider) skips the redecode entirely.
    @discardableResult
    nonisolated private func loadWatermarkTextures(_ assetIDs: [UUID]) -> [UUID: (slice: Int, aspect: Double)] {
        var distinctIDs: [UUID] = []
        var seen = Set<UUID>()
        for id in assetIDs where !seen.contains(id) {
            seen.insert(id)
            distinctIDs.append(id)
        }
        guard !distinctIDs.isEmpty else {
            watermarkTexture = nil
            lastBuiltWatermarkAssetIDs = []
            lastBuiltWatermarkAspects = [:]
            return [:]
        }
        // The library revision invalidates the cache when an asset is deleted, replaced, or
        // finishes syncing — otherwise the live preview keeps compositing the stale texture.
        let libraryRevision = WatermarkStore.libraryRevision.load(ordering: .relaxed)
        let cached = watermarkStateSnapshot()
        if cached.texture != nil, distinctIDs == cached.lastBuiltAssetIDs,
           cached.lastBuiltLibraryRevision == libraryRevision {
            return cached.lastBuiltAspects
        }
        // On the live main-thread path, avoid hammering CloudCoordinatedIO.readData at 120 Hz
        // when a watermark asset is missing or iCloud-evicted: reuse the last partial/empty build
        // for a short cooldown window unless the library revision or requested asset set changes.
        let isLivePath: Bool
        if case .mainThread = stateExecutor { isLivePath = true } else { isLivePath = false }
        let decodedCache = WatermarkDecodedImageCache.shared
        let cacheGeneration = decodedCache.generation
        if isLivePath,
           distinctIDs == cached.lastFailedAssetIDs,
           cached.lastFailedLibraryRevision == libraryRevision,
           cached.lastFailedCacheGeneration == cacheGeneration,
           let retryAfter = cached.failedRetryAfter,
           ContinuousClock.now < retryAfter {
            return cached.lastBuiltAspects
        }

        var decoded: [(id: UUID, image: CGImage)] = []
        var failedIDs: [UUID] = []
        // Live preview only: PNGs still loading in the background (see below).
        var pendingIDs: [UUID] = []
        for id in distinctIDs {
            if let image = decodedCache.image(for: id, revision: libraryRevision) {
                decoded.append((id, image))
                continue
            }
            if isLivePath {
                // Never read on the main thread: resolving the iCloud container and the
                // coordinated read of an evicted PNG block until it downloads (indefinitely
                // offline). Load in the background and redraw when it lands.
                if decodedCache.recentlyFailed(id, revision: libraryRevision) {
                    failedIDs.append(id)
                } else {
                    pendingIDs.append(id)
                }
                continue
            }
            guard let cgImage = Self.readWatermarkImage(assetID: id) else {
                failedIDs.append(id)
                continue
            }
            decodedCache.store(cgImage, for: id, revision: libraryRevision)
            decoded.append((id, cgImage))
        }
        if !pendingIDs.isEmpty {
            decodedCache.loadInBackground(pendingIDs, revision: libraryRevision)
        }
        // Exports consult this so a file rendered without a layer is reported, even when the
        // PNG exists but its (coordinated) read failed, e.g. mid-sync.
        WatermarkTextureLoadFailures.record(failed: failedIDs, loaded: decoded.map(\.id))
        let unresolvedIDs = failedIDs + pendingIDs
        guard !decoded.isEmpty else {
            updateWatermarkState {
                $0.texture = nil
                $0.lastBuiltAssetIDs = []
                $0.lastBuiltLibraryRevision = libraryRevision
                $0.lastBuiltAspects = [:]
                $0.lastFailedAssetIDs = distinctIDs
                $0.lastFailedLibraryRevision = libraryRevision
                $0.failedRetryAfter = .now + .seconds(2)
                $0.lastFailedCacheGeneration = cacheGeneration
            }
            return [:]
        }

        let maxW = decoded.map(\.image.width).max() ?? 1
        let maxH = decoded.map(\.image.height).max() ?? 1
        let desc = MTLTextureDescriptor()
        desc.textureType = .type2DArray
        // sRGB-tagged format: Metal automatically linearizes the gamma-encoded bytes on
        // sample, matching the rest of this pipeline (which composites in linear light).
        // Plain .rgba8Unorm would treat the stored sRGB bytes as already-linear, visibly
        // shifting the watermark's color/brightness wherever it isn't pure black/white.
        desc.pixelFormat = .rgba8Unorm_srgb
        desc.width = maxW
        desc.height = maxH
        desc.arrayLength = decoded.count
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else {
            watermarkTexture = nil
            lastBuiltWatermarkAssetIDs = []
            lastBuiltWatermarkAspects = [:]
            return [:]
        }

        let rgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var mapping: [UUID: (slice: Int, aspect: Double)] = [:]
        for (slice, entry) in decoded.enumerated() {
            let w = entry.image.width, h = entry.image.height
            guard let context = CGContext(
                data: nil, width: maxW, height: maxH, bitsPerComponent: 8, bytesPerRow: maxW * 4,
                space: rgbColorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { continue }
            // Render into the full (maxW, maxH) slice so every layer fills normalized [0, 1] UV
            // without exposing uninitialized texels when layers have different pixel sizes.
            // Preserve the asset's true aspect ratio in `mapping` so `halfExtent` stays exact.
            // No extra flip: `context.draw` already writes row 0 = top row, matching Metal v=0.
            context.interpolationQuality = .high
            context.draw(entry.image, in: CGRect(x: 0, y: 0, width: maxW, height: maxH))
            guard let pixelData = context.data else { continue }
            tex.replace(
                region: MTLRegionMake2D(0, 0, maxW, maxH), mipmapLevel: 0, slice: slice,
                withBytes: pixelData, bytesPerRow: maxW * 4, bytesPerImage: maxW * maxH * 4
            )
            mapping[entry.id] = (slice, Double(w) / Double(h))
        }

        updateWatermarkState {
            $0.texture = tex
            // A partial build (an asset failed to load) is used for this render; on live preview
            // we memoize the failure with a short cooldown so 120 Hz drags don't re-enter
            // NSFileCoordinator on every tick, while exports still retry on the next render.
            $0.lastBuiltAssetIDs = unresolvedIDs.isEmpty ? distinctIDs : []
            $0.lastBuiltLibraryRevision = libraryRevision
            $0.lastBuiltAspects = mapping
            $0.lastFailedAssetIDs = unresolvedIDs.isEmpty ? [] : distinctIDs
            $0.lastFailedLibraryRevision = unresolvedIDs.isEmpty ? -1 : libraryRevision
            $0.failedRetryAfter = unresolvedIDs.isEmpty ? nil : (.now + .seconds(2))
            $0.lastFailedCacheGeneration = cacheGeneration
        }
        return mapping
    }

    /// Coordinated read + decode of one library asset's PNG. Blocking: never call on main.
    nonisolated static func readWatermarkImage(assetID id: UUID) -> CGImage? {
        guard let data = try? CloudCoordinatedIO.readData(at: WatermarkStore.resolvedImageURL(forAssetID: id)),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = watermarkImage(from: source),
              cgImage.width > 0, cgImage.height > 0 else { return nil }
        return cgImage
    }

    /// Builds the per-layer `WatermarkParams` (center/halfExtent/opacity/textureLayer) for
    /// `layers` at `imageSize` (the render target's pixel dimensions — the same frame the
    /// kernel samples `uv` in), (re)loading the texture array as needed, and returns each
    /// layer's assigned order-buffer slot index. Mirrors `refreshBrushAlpha`'s split from
    /// `updateParams`: called there directly when a persistent source texture size is already
    /// known (live preview), and again explicitly by `renderOffscreenSerial` once the export's
    /// working resolution is known (the ephemeral offscreen pipeline has no persistent source
    /// texture at `updateParams` time).
    @discardableResult
    nonisolated func refreshWatermarkParams(_ layers: [WatermarkLayer], imageSize: MTLSize) -> [UUID: Int] {
        preconditionOnStateExecutor()
        guard !layers.isEmpty, imageSize.width > 0, imageSize.height > 0,
              let wmBuf = watermarkParamsBufferHandle.resource else {
            watermarkTexture = nil
            lastBuiltWatermarkAssetIDs = []
            lastBuiltWatermarkAspects = [:]
            return [:]
        }
        let capped = Array(layers.prefix(Self.maxWatermarks))
        let assetMapping = loadWatermarkTextures(capped.map(\.libraryAssetID))

        var indexByID: [UUID: Int] = [:]
        let wmPtr = wmBuf.contents().bindMemory(to: WatermarkParams.self, capacity: Self.maxWatermarks)
        for (i, layer) in capped.enumerated() {
            indexByID[layer.id] = i
            var wp = WatermarkParams()
            wp.opacity = Float(layer.opacity)
            if let (slice, aspect) = assetMapping[layer.libraryAssetID] {
                let half = layer.geometry.renderedHalfExtentUV(
                    assetAspect: aspect,
                    imageWidth: Double(imageSize.width),
                    imageHeight: Double(imageSize.height)
                )
                wp.center = SIMD2<Float>(Float(layer.geometry.centerX), Float(layer.geometry.centerY))
                wp.halfExtent = SIMD2<Float>(Float(half.halfWidthUV), Float(half.halfHeightUV))
                wp.textureLayer = UInt32(slice)
            }
            // Missing asset (deleted from the library): halfExtent stays (0,0), which
            // `applyWatermark` treats as a no-op rather than sampling garbage.
            wmPtr[i] = wp
        }
        return indexByID
    }

    // MARK: - Render

    /// Allocates one transient half-float working texture. Mipmaps are generated only when the
    /// following pass is spatial, so pointwise-only segments do not pay the blit cost.
    nonisolated private func makeRenderGraphTexture(width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: width,
            height: height,
            mipmapped: true
        )
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        return device.makeTexture(descriptor: desc)
    }

    /// Returns a working texture for the multi-pass graph. With `reuse`, the live preview keeps
    /// one ping and one pong per engine (keyed by size; the format is fixed at rgba16Float)
    /// instead of allocating two full-size mipmapped textures per drawn frame. Every pass fully
    /// overwrites its output and mips are regenerated before any spatial read, so a reused
    /// texture yields the same pixels as a fresh one.
    nonisolated private func renderGraphIntermediate(
        _ slot: WritableKeyPath<ExecutorOwnedRenderScratchState.Storage, MTLTexture?>,
        width: Int,
        height: Int,
        reuse: Bool
    ) -> MTLTexture? {
        if reuse,
           let cached = executorOwnedRenderScratchStateSnapshot()[keyPath: slot],
           cached.width == width, cached.height == height,
           cached.pixelFormat == .rgba16Float {
            return cached
        }
        guard let texture = makeRenderGraphTexture(width: width, height: height) else { return nil }
        updateRenderScratchState { state in
            state.intermediateAllocationCount += 1
            if reuse { state[keyPath: slot] = texture }
        }
        return texture
    }

    /// Encodes one edit-kernel dispatch using an immutable parameter snapshot. `setBytes` is
    /// important here: every pass has a different order range/execution mode, while the shared
    /// `paramsBuffer` remains the canonical state consumed by scopes and future redraws.
    nonisolated private func encodeEditPass(
        source: MTLTexture,
        destination: MTLTexture,
        params: EditParams,
        redacted: MTLTexture? = nil,
        lumFeatherMatte: MTLTexture? = nil,
        overlayLumFeatherMatte: MTLTexture? = nil,
        commandBuffer: MTLCommandBuffer
    ) -> Bool {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return false }
        var passParams = params
        encoder.setComputePipelineState(pipelineState)
        encoder.setTexture(source, index: 0)
        // The Redact chain's output for this pass's anonymizer node; passes without one bind
        // their input (never sampled) so the slot is always valid.
        encoder.setTexture(redacted ?? source, index: 6)
        // Separable Gaussian-blurred luminance matte for this pass's feathered luminance mask;
        // passes without one bind their input (never sampled) so the slot is always valid.
        encoder.setTexture(lumFeatherMatte ?? source, index: 7)
        // Preserved or on-demand feathered luminance matte for the selected mask overlay;
        // passes without one bind their input (never sampled) so the slot is always valid.
        encoder.setTexture(overlayLumFeatherMatte ?? source, index: 8)
        encoder.setTexture(destination, index: 1)
        encoder.setTexture(lutTextureRing.activeTexture, index: 2)
        encoder.setTexture(brushAlphaTexture ?? emptyBrushAlphaHandle.resource, index: 3)
        encoder.setTexture(watermarkTexture ?? emptyWatermarkTextureHandle.resource, index: 4)
        encoder.setTexture(colorLUTTextureRing.activeTexture, index: 5)
        encoder.setBytes(&passParams, length: MemoryLayout<EditParams>.stride, index: 0)
        // Snapshot small uniform buffers inline via `setBytes` (Metal limit: 4096 B) so 120 Hz
        // slider updates on `.storageModeShared` buffers never race in-flight GPU frames.
        if let maskBuffer = maskBufferHandle.resource {
            if maskBuffer.length <= 4096 {
                encoder.setBytes(maskBuffer.contents(), length: maskBuffer.length, index: 1)
            } else {
                encoder.setBuffer(maskBuffer, offset: 0, index: 1)
            }
        }
        if let hslBuffer = hslBufferHandle.resource {
            if hslBuffer.length <= 4096 {
                encoder.setBytes(hslBuffer.contents(), length: hslBuffer.length, index: 2)
            } else {
                encoder.setBuffer(hslBuffer, offset: 0, index: 2)
            }
        }
        if let orderBuffer = orderBufferHandle.resource {
            if orderBuffer.length <= 4096 {
                encoder.setBytes(orderBuffer.contents(), length: orderBuffer.length, index: 3)
            } else {
                encoder.setBuffer(orderBuffer, offset: 0, index: 3)
            }
        }
        if let watermarkParamsBuffer = watermarkParamsBufferHandle.resource {
            if watermarkParamsBuffer.length <= 4096 {
                encoder.setBytes(watermarkParamsBuffer.contents(), length: watermarkParamsBuffer.length, index: 4)
            } else {
                encoder.setBuffer(watermarkParamsBuffer, offset: 0, index: 4)
            }
        }
        encoder.dispatchThreads(
            MTLSize(
                width: Int(params.drawableSize.x),
                height: Int(params.drawableSize.y),
                depth: 1
            ),
            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
        )
        encoder.endEncoding()
        return true
    }

    /// Returns a non-mipmapped working texture for the Redact chain (reused like ping/pong).
    nonisolated private func redactScratch(
        _ slot: WritableKeyPath<ExecutorOwnedRenderScratchState.Storage, MTLTexture?>,
        width: Int,
        height: Int,
        reuse: Bool
    ) -> MTLTexture? {
        if reuse,
           let cached = executorOwnedRenderScratchStateSnapshot()[keyPath: slot],
           cached.width == width, cached.height == height {
            return cached
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        updateRenderScratchState { state in
            state.intermediateAllocationCount += 1
            if reuse { state[keyPath: slot] = texture }
        }
        return texture
    }

    /// Encodes the Redact Anonymizer chain (distort → blur → mosaic → frost) over `input` and
    /// returns its output, a texture of the same size and frame. `imageSize` is the render's
    /// full source frame (the plugin's resolution reference); `frame` maps `input`'s pixels
    /// into it. Returns nil when the chain can't be encoded — the caller then fails the render
    /// rather than presenting un-redacted pixels.
    nonisolated private func encodeRedactChain(
        _ parameters: RedactParameters,
        input: MTLTexture,
        imageSize: SIMD2<Float>,
        frame: RedactFrameTransform,
        commandBuffer: MTLCommandBuffer,
        reuse: Bool
    ) -> MTLTexture? {
        guard redactPipelineStates.count == RedactKernel.allCases.count else {
            metalPipelineLog.error("Redact Anonymizer kernels unavailable; refusing anonymizer render")
            return nil
        }
        let width = input.width
        let height = input.height
        let settings = RedactRenderSettings(parameters, imageSize: imageSize)
        let stages = RedactStage.stages(for: settings, textureScale: frame.textureScale)
        guard let output = redactScratch(\.redactOut, width: width, height: height, reuse: reuse)
        else { return nil }
        var scratchA: MTLTexture?
        var scratchB: MTLTexture?
        if stages.count > 1 {
            scratchA = redactScratch(\.redactA, width: width, height: height, reuse: reuse)
            guard scratchA != nil else { return nil }
        }
        if stages.count > 2 {
            scratchB = redactScratch(\.redactB, width: width, height: height, reuse: reuse)
            guard scratchB != nil else { return nil }
        }
        let base = settings.passParams(width: width, height: height, frame: frame)
        var current = input
        for (index, stage) in stages.enumerated() {
            let target: MTLTexture
            let reduced = stage.kernel == .downsample || (stage.kernel == .blur && stage.scaleFactor > 1)
            if reduced {
                let factor = max(stage.scaleFactor, 1)
                let reducedWidth = (width + factor - 1) / factor
                let reducedHeight = (height + factor - 1) / factor
                let slot: WritableKeyPath<ExecutorOwnedRenderScratchState.Storage, MTLTexture?> =
                    stage.kernel == .downsample || stage.blurDirection == 1 ? \.redactReducedA : \.redactReducedB
                guard let texture = redactScratch(slot, width: reducedWidth, height: reducedHeight, reuse: reuse)
                else { return nil }
                target = texture
            } else if index == stages.count - 1 {
                target = output
            } else if let scratchA, current !== scratchA {
                target = scratchA
            } else if let scratchB {
                target = scratchB
            } else {
                return nil
            }
            guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return nil }
            var params = base
            params.width = Int32(target.width)
            params.height = Int32(target.height)
            params.blurDir = stage.blurDirection
            params.blurRadius = Int32(stage.blurRadius.rounded(.up))
            params.blurSigma = stage.blurSigma
            params.scaleFactor = Int32(stage.scaleFactor)
            encoder.setComputePipelineState(redactPipelineStates[stage.kernel.rawValue])
            encoder.setTexture(current, index: 0)
            encoder.setTexture(target, index: 1)
            encoder.setBytes(&params, length: MemoryLayout<RedactPassParams>.stride, index: 0)
            encoder.dispatchThreads(
                MTLSize(width: target.width, height: target.height, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
            )
            encoder.endEncoding()
            current = target
        }
        return output
    }

    /// The Redact chain for `renderPass` (nil output and true when it needs none).
    nonisolated private func encodeRedactIfNeeded(
        for renderPass: EditRenderPass?,
        input: MTLTexture,
        inputInDrawableFrame: Bool,
        params: EditParams,
        commandBuffer: MTLCommandBuffer,
        reuse: Bool
    ) -> (ok: Bool, texture: MTLTexture?) {
        guard let redact = renderPass?.redact else { return (true, nil) }
        let frame = inputInDrawableFrame
            ? RedactFrameTransform.viewport(
                drawableSize: SIMD2(Float(input.width), Float(input.height)),
                sourceSize: params.sourceSize,
                viewportOrigin: params.viewportOrigin,
                viewportSize: params.viewportSize,
                viewportCenter: params.viewportCenter,
                viewportRotation: params.viewportRotation
            )
            : RedactFrameTransform(
                linear: simd_float2x2(diagonal: SIMD2(
                    params.sourceSize.x / Float(max(input.width, 1)),
                    params.sourceSize.y / Float(max(input.height, 1))
                )),
                offset: .zero
            )
        let texture = encodeRedactChain(
            redact,
            input: input,
            imageSize: params.sourceSize,
            frame: frame,
            commandBuffer: commandBuffer,
            reuse: reuse
        )
        return (texture != nil, texture)
    }

    /// Returns a compact R16Float scratch texture for the separable 2D Gaussian luminance matte.
    nonisolated private func luminanceMatteScratch(
        _ slot: WritableKeyPath<ExecutorOwnedRenderScratchState.Storage, MTLTexture?>,
        width: Int,
        height: Int,
        reuse: Bool
    ) -> MTLTexture? {
        if reuse,
           let cached = executorOwnedRenderScratchStateSnapshot()[keyPath: slot],
           cached.width == width, cached.height == height,
           cached.pixelFormat == .r16Float {
            return cached
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r16Float, width: width, height: height, mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        updateRenderScratchState { state in
            state.intermediateAllocationCount += 1
            if reuse { state[keyPath: slot] = texture }
        }
        return texture
    }

    struct LuminanceMattePlan: Equatable {
        let matteWidth: Int
        let matteHeight: Int
        let downsampleFactor: Int
        let sigmaInput: Double
        let sigmaX: Double
        let sigmaY: Double
        let radiusX: Int32
        let radiusY: Int32
        let invTwoSigmaSqX: Float
        let invTwoSigmaSqY: Float
    }

    /// Largest Gaussian sigma (in matte pixels) blurred directly before stepping down to the next
    /// power-of-two matte size. Keeps small feathers at full resolution (zero pixelation) and
    /// guarantees every downsampled level keeps sigma >= 6 matte pixels (bilinear error < 0.001).
    nonisolated static let luminanceMatteMaxDirectSigma: Double = 12.0

    nonisolated static func luminanceMattePlan(
        inputWidth: Int,
        inputHeight: Int,
        spatialFeather: Double
    ) -> LuminanceMattePlan? {
        guard inputWidth > 0, inputHeight > 0, spatialFeather > 0.001 else { return nil }
        let f = min(max(spatialFeather, 0), 1)
        let inputLongEdge = Double(max(inputWidth, inputHeight))
        let sigmaInput = max(inputLongEdge * (0.002 * f + 0.038 * f * f), 0.35)

        let maxDim = max(inputWidth, inputHeight)
        var factor = 1
        while sigmaInput / Double(factor) > luminanceMatteMaxDirectSigma,
              factor * 2 <= maxDim {
            factor *= 2
        }

        let matteW = factor == 1 ? inputWidth : max(1, (inputWidth + factor - 1) / factor)
        let matteH = factor == 1 ? inputHeight : max(1, (inputHeight + factor - 1) / factor)
        let scaleX = Double(inputWidth) / Double(matteW)
        let scaleY = Double(inputHeight) / Double(matteH)

        // Box downsample (variance s²/12) + bilinear upsample (variance s²/6) contribute s²/4
        // when downsampled; subtract that variance so power-of-two transitions stay seamless.
        func axisParams(scale: Double) -> (sigma: Double, radius: Int32, invTwoSigmaSq: Float) {
            let sigma: Double
            if scale > 1.0001 {
                let reducedVar = max(
                    sigmaInput * sigmaInput - (scale * scale) / 4.0,
                    0.25 * scale * scale
                )
                sigma = max(sqrt(reducedVar) / scale, 0.35)
            } else {
                sigma = sigmaInput
            }
            let radius = Int32(max(1, min(Int(ceil(sigma * 3.0)), 128)))
            let invTwoSigmaSq = Float(1.0 / max(2.0 * sigma * sigma, 1e-4))
            return (sigma, radius, invTwoSigmaSq)
        }

        let xAxis = axisParams(scale: scaleX)
        let yAxis = axisParams(scale: scaleY)
        return LuminanceMattePlan(
            matteWidth: matteW,
            matteHeight: matteH,
            downsampleFactor: factor,
            sigmaInput: sigmaInput,
            sigmaX: xAxis.sigma,
            sigmaY: yAxis.sigma,
            radiusX: xAxis.radius,
            radiusY: yAxis.radius,
            invTwoSigmaSqX: xAxis.invTwoSigmaSq,
            invTwoSigmaSqY: yAxis.invTwoSigmaSq
        )
    }

    /// Builds and blurs a true 2D separable Gaussian luminance matte for `range` on `input`.
    nonisolated private func encodeLuminanceMatte(
        range: LuminanceRangeMask,
        input: MTLTexture,
        targetSlot: WritableKeyPath<ExecutorOwnedRenderScratchState.Storage, MTLTexture?> = \.lumMatteA,
        commandBuffer: MTLCommandBuffer,
        reuse: Bool
    ) -> MTLTexture? {
        guard let plan = Self.luminanceMattePlan(
                  inputWidth: input.width,
                  inputHeight: input.height,
                  spatialFeather: range.spatialFeather
              ),
              let buildState = buildLuminanceMattePipelineState,
              let blurState = blurLuminanceMatte1DPipelineState else {
            return nil
        }

        let matteW = plan.matteWidth
        let matteH = plan.matteHeight

        guard let matteA = luminanceMatteScratch(targetSlot, width: matteW, height: matteH, reuse: reuse),
              let matteB = luminanceMatteScratch(\.lumMatteB, width: matteW, height: matteH, reuse: reuse),
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            return nil
        }

        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: matteW, height: matteH, depth: 1)

        // 1. Evaluate the tonal luminance mask into matteA (full-res for small feathers,
        // area-weighted box average of per-pixel luminance weights when downsampled).
        var buildParams = LuminanceMatteBuildParams(
            lumMin: Float(range.minLuminance),
            lumMax: Float(range.maxLuminance),
            lumFeatherLow: Float(range.featherLow),
            lumFeatherHigh: Float(range.featherHigh),
            width: UInt32(matteW),
            height: UInt32(matteH)
        )
        encoder.setComputePipelineState(buildState)
        encoder.setTexture(input, index: 0)
        encoder.setTexture(matteA, index: 1)
        encoder.setBytes(&buildParams, length: MemoryLayout<LuminanceMatteBuildParams>.stride, index: 0)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: tg)

        // 2. Separable horizontal + vertical exact Gaussian blur (matteA → matteB → matteA).
        var hBlur = LuminanceMatteBlurParams(
            width: UInt32(matteW),
            height: UInt32(matteH),
            axis: 0,
            radius: plan.radiusX,
            invTwoSigmaSq: plan.invTwoSigmaSqX
        )
        encoder.setComputePipelineState(blurState)
        encoder.setTexture(matteA, index: 0)
        encoder.setTexture(matteB, index: 1)
        encoder.setBytes(&hBlur, length: MemoryLayout<LuminanceMatteBlurParams>.stride, index: 0)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: tg)

        var vBlur = LuminanceMatteBlurParams(
            width: UInt32(matteW),
            height: UInt32(matteH),
            axis: 1,
            radius: plan.radiusY,
            invTwoSigmaSq: plan.invTwoSigmaSqY
        )
        encoder.setTexture(matteB, index: 0)
        encoder.setTexture(matteA, index: 1)
        encoder.setBytes(&vBlur, length: MemoryLayout<LuminanceMatteBlurParams>.stride, index: 0)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: tg)

        encoder.endEncoding()
        return matteA
    }

    /// Builds and blurs a true 2D separable Gaussian luminance matte for `renderPass` on `input`.
    nonisolated private func encodeLuminanceMatteIfNeeded(
        for renderPass: EditRenderPass?,
        input: MTLTexture,
        targetSlot: WritableKeyPath<ExecutorOwnedRenderScratchState.Storage, MTLTexture?> = \.lumMatteA,
        commandBuffer: MTLCommandBuffer,
        reuse: Bool
    ) -> MTLTexture? {
        guard let range = renderPass?.luminanceFeather else { return nil }
        return encodeLuminanceMatte(
            range: range,
            input: input,
            targetSlot: targetSlot,
            commandBuffer: commandBuffer,
            reuse: reuse
        )
    }

    /// Encodes either the historical one-dispatch fast path or the compiled multi-pass graph.
    /// Source-frame graphs render stable full-image intermediates; crop-output graphs retain the
    /// current drawable mapping so crop-relative watermarks preserve their existing semantics.
    nonisolated private func encodeRenderGraph(
        source: MTLTexture,
        destination: MTLTexture,
        baseParams: EditParams,
        workingInOutputFrame: Bool,
        commandBuffer: MTLCommandBuffer,
        reuseIntermediates: Bool = false
    ) -> Bool {
        let passState = renderPassStateSnapshot()
        let renderPassPlan = passState.plan
        let orderEntries = passState.orderEntries
        let overlayLumRange = passState.overlayLuminanceFeather
        let overlayMaskIndex = baseParams.maskOverlayIndex >= 0 ? Int(baseParams.maskOverlayIndex) : nil

        func passContainsMask(_ pass: EditRenderPass?, maskIndex: Int) -> Bool {
            guard let pass else { return false }
            let start = pass.orderOffset
            let end = min(start + pass.orderCount, orderEntries.count)
            guard start >= 0, start < end else { return false }
            let target = UInt32(maskIndex)
            return orderEntries[start..<end].contains(target)
        }

        guard renderPassPlan.count > 1 else {
            if reuseIntermediates {
                releaseRenderGraphIntermediates(
                    keepingRedactScratch: renderPassPlan.first?.redact != nil,
                    keepingLuminanceScratch: renderPassPlan.first?.luminanceFeather != nil
                        || (overlayMaskIndex != nil && overlayLumRange != nil)
                )
            }
            var params = baseParams
            params.orderOffset = UInt32(renderPassPlan.first?.orderOffset ?? 0)
            params.orderCount = UInt32(
                renderPassPlan.first?.orderCount ?? Int(baseParams.orderCount)
            )
            params.executionFlags = 0
            let redacted = encodeRedactIfNeeded(
                for: renderPassPlan.first,
                input: source,
                inputInDrawableFrame: false,
                params: baseParams,
                commandBuffer: commandBuffer,
                reuse: reuseIntermediates
            )
            guard redacted.ok else { return false }
            let lumMatte = encodeLuminanceMatteIfNeeded(
                for: renderPassPlan.first,
                input: source,
                commandBuffer: commandBuffer,
                reuse: reuseIntermediates
            )
            var overlayLumMatte: MTLTexture? = nil
            if let overlayMaskIndex,
               let overlayLumRange,
               !passContainsMask(renderPassPlan.first, maskIndex: overlayMaskIndex) {
                overlayLumMatte = encodeLuminanceMatte(
                    range: overlayLumRange,
                    input: source,
                    targetSlot: \.lumMatteOverlay,
                    commandBuffer: commandBuffer,
                    reuse: reuseIntermediates
                )
                if overlayLumMatte != nil {
                    params.executionFlags |= Self.executionHasOverlayLumMatte
                }
            }
            return encodeEditPass(
                source: source,
                destination: destination,
                params: params,
                redacted: redacted.texture,
                lumFeatherMatte: lumMatte,
                overlayLumFeatherMatte: overlayLumMatte,
                commandBuffer: commandBuffer
            )
        }

        let workingWidth = workingInOutputFrame
            ? Int(baseParams.drawableSize.x)
            : source.width
        let workingHeight = workingInOutputFrame
            ? Int(baseParams.drawableSize.y)
            : source.height
        guard workingWidth > 0, workingHeight > 0,
              let ping = renderGraphIntermediate(
                  \.ping, width: workingWidth, height: workingHeight, reuse: reuseIntermediates
              )
        else { return false }
        let pong: MTLTexture?
        if renderPassPlan.count > 2 {
            pong = renderGraphIntermediate(
                \.pong, width: workingWidth, height: workingHeight, reuse: reuseIntermediates
            )
            guard pong != nil else { return false }
        } else {
            pong = nil
            if reuseIntermediates { updateRenderScratchState { $0.pong = nil } }
        }

        var current = source
        var writeToPing = true
        var overlayLumMatte: MTLTexture? = nil
        var overlayLumMatteInDrawableFrame = false
        for (index, renderPass) in renderPassPlan.enumerated() {
            let isLast = index == renderPassPlan.count - 1
            let output: MTLTexture
            if isLast {
                output = destination
            } else if writeToPing {
                output = ping
            } else if let pong {
                output = pong
            } else {
                return false
            }
            var params = baseParams
            params.orderOffset = UInt32(renderPass.orderOffset)
            params.orderCount = UInt32(renderPass.orderCount)
            if isLast {
                // The last layer segment also serves as presentation: it maps a source-frame
                // intermediate through the current viewport (or samples an output-frame
                // intermediate directly) and applies output transforms exactly once.
                params.executionFlags = workingInOutputFrame
                    ? Self.executionInputInDrawableFrame
                    : 0
            } else {
                params.drawableSize = SIMD2<Float>(Float(workingWidth), Float(workingHeight))
                params.scale = SIMD2<Float>(
                    Float(workingWidth) / Float(max(source.width, 1)),
                    Float(workingHeight) / Float(max(source.height, 1))
                )
                params.executionFlags = Self.executionIntermediate
                if workingInOutputFrame {
                    if index > 0 {
                        params.executionFlags |= Self.executionInputInDrawableFrame
                    }
                } else {
                    params.viewportOrigin = .zero
                    params.viewportSize = SIMD2<Float>(1, 1)
                    params.viewportCenter = SIMD2<Float>(0.5, 0.5)
                    params.viewportRotation = 0
                    params.cropHalfExtent = SIMD2<Float>(0.5, 0.5)
                    params.watermarkFrame = 0
                    params.executionFlags |= Self.executionIdentitySourceFrame
                }
            }
            if isLast, workingInOutputFrame {
                // The current texture is already in output coordinates after the first
                // intermediate segment; preserve the source UV mapping only for mask geometry.
                if index > 0 {
                    params.executionFlags |= Self.executionInputInDrawableFrame
                }
            }

            let redacted = encodeRedactIfNeeded(
                for: renderPass,
                input: current,
                inputInDrawableFrame: workingInOutputFrame && index > 0,
                params: baseParams,
                commandBuffer: commandBuffer,
                reuse: reuseIntermediates
            )
            guard redacted.ok else { return false }
            let isOverlayPass = overlayMaskIndex.map { passContainsMask(renderPass, maskIndex: $0) } ?? false
            let preserveOverlayMatte = isOverlayPass && !isLast && renderPass.luminanceFeather != nil
            let lumMatte = encodeLuminanceMatteIfNeeded(
                for: renderPass,
                input: current,
                targetSlot: preserveOverlayMatte ? \.lumMatteOverlay : \.lumMatteA,
                commandBuffer: commandBuffer,
                reuse: reuseIntermediates
            )
            if preserveOverlayMatte, let lumMatte {
                overlayLumMatte = lumMatte
                overlayLumMatteInDrawableFrame = workingInOutputFrame && index > 0
            }
            if isLast && !isOverlayPass && overlayLumMatte == nil,
               overlayMaskIndex != nil,
               let overlayLumRange {
                // Muted feathered luminance mask: evaluate its Gaussian matte against the final
                // pass's input so overlay previews match its spatial feather and UV frame.
                overlayLumMatte = encodeLuminanceMatte(
                    range: overlayLumRange,
                    input: current,
                    targetSlot: \.lumMatteOverlay,
                    commandBuffer: commandBuffer,
                    reuse: reuseIntermediates
                )
                overlayLumMatteInDrawableFrame = workingInOutputFrame && index > 0
            }
            if isLast && !isOverlayPass && overlayLumMatte != nil {
                params.executionFlags |= Self.executionHasOverlayLumMatte
                if overlayLumMatteInDrawableFrame {
                    params.executionFlags |= Self.executionOverlayLumMatteInDrawableFrame
                }
            }
            guard encodeEditPass(
                source: current,
                destination: output,
                params: params,
                redacted: redacted.texture,
                lumFeatherMatte: lumMatte,
                overlayLumFeatherMatte: isLast ? overlayLumMatte : nil,
                commandBuffer: commandBuffer
            ) else { return false }
            current = output
            if !isLast {
                writeToPing.toggle()
            }

            if index + 1 < renderPassPlan.count,
               renderPassPlan[index + 1].requiresMipmappedInput {
                guard let blit = commandBuffer.makeBlitCommandEncoder() else { return false }
                blit.generateMipmaps(for: current)
                blit.endEncoding()
            }
        }
        return true
    }

    /// Renders the compiled graph to a drawable. Returns true on success.
    nonisolated func render(
        to drawable: CAMetalDrawable,
        drawableSize: CGSize,
        useNearestNeighbor: Bool = false
    ) -> Bool {
        preconditionOnStateExecutor()
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              encodeLiveFrame(
                  destination: drawable.texture,
                  drawableSize: drawableSize,
                  useNearestNeighbor: useNearestNeighbor,
                  commandBuffer: commandBuffer
              ) else { return false }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        return true
    }

    /// Test seam for the live frame encoder: renders exactly what `render(to:)` would put on
    /// the drawable into `texture` (rgba16Float, shaderWrite) and waits for completion.
    nonisolated func renderLiveFrameForTesting(into texture: MTLTexture) -> Bool {
        preconditionOnStateExecutor()
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              encodeLiveFrame(
                  destination: texture,
                  drawableSize: CGSize(width: texture.width, height: texture.height),
                  useNearestNeighbor: false,
                  commandBuffer: commandBuffer
              ) else { return false }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        return commandBuffer.status == .completed
    }

    /// Encodes a live snapshot onto `commandQueue` without blocking the caller, returning the
    /// committed command buffer and target texture for synchronous or off-main readback.
    nonisolated private func encodeLiveSnapshot(
        crop: CameraRawCrop?,
        exifOrientation: Int,
        maxLongEdge: Int,
        dedicatedTexture: Bool
    ) -> (commandBuffer: MTLCommandBuffer, texture: MTLTexture, width: Int, height: Int)? {
        preconditionOnStateExecutor()
        guard let source = sourceTexture,
              let buffer = paramsBufferHandle.resource,
              source.width > 0, source.height > 0, maxLongEdge > 0 else { return nil }

        let displayCrop: CameraRawCrop?
        if let sensorCrop = crop, sensorCrop.isEffectiveCrop {
            displayCrop = sensorCrop.transformedForDisplay(orientation: exifOrientation)
        } else {
            displayCrop = nil
        }

        let rawW: Double
        let rawH: Double
        if let displayCrop {
            let left = min(displayCrop.left ?? 0, displayCrop.right ?? 1)
            let right = max(displayCrop.left ?? 0, displayCrop.right ?? 1)
            let top = min(displayCrop.top ?? 0, displayCrop.bottom ?? 1)
            let bottom = max(displayCrop.top ?? 0, displayCrop.bottom ?? 1)
            rawW = Double(source.width) * max(right - left, 0.0001)
            rawH = Double(source.height) * max(bottom - top, 0.0001)
        } else {
            rawW = Double(source.width)
            rawH = Double(source.height)
        }

        let longEdge = max(rawW, rawH)
        let downscale = longEdge > Double(maxLongEdge) ? Double(maxLongEdge) / longEdge : 1.0
        let outputWidth = max(1, Int((rawW * downscale).rounded()))
        let outputHeight = max(1, Int((rawH * downscale).rounded()))

        let outTexture: MTLTexture?
        if dedicatedTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float,
                width: outputWidth,
                height: outputHeight,
                mipmapped: false
            )
            desc.usage = [.shaderRead, .shaderWrite]
            desc.storageMode = .shared
            outTexture = device.makeTexture(descriptor: desc)
        } else {
            outTexture = updateRenderScratchState { state in
                if let existing = state.comparisonSnapshot,
                   existing.width == outputWidth,
                   existing.height == outputHeight {
                    return existing
                }
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rgba16Float,
                    width: outputWidth,
                    height: outputHeight,
                    mipmapped: false
                )
                desc.usage = [.shaderRead, .shaderWrite]
                desc.storageMode = .shared
                let created = device.makeTexture(descriptor: desc)
                state.comparisonSnapshot = created
                return created
            }
        }
        guard let outTexture,
              let commandBuffer = commandQueue.makeCommandBuffer() else { return nil }

        var snapshotParams = buffer.contents().bindMemory(to: EditParams.self, capacity: 1).pointee
        snapshotParams.scale = SIMD2<Float>(
            Float(outputWidth) / Float(source.width),
            Float(outputHeight) / Float(source.height)
        )
        snapshotParams.sourceSize = SIMD2<Float>(Float(source.width), Float(source.height))
        snapshotParams.drawableSize = SIMD2<Float>(Float(outputWidth), Float(outputHeight))
        snapshotParams.useNearestNeighbor = 0
        snapshotParams.maskOverlayIndex = -1
        snapshotParams.maskOverlayOpacity = 0
        snapshotParams.maskOverlayMode = 0

        if let displayCrop {
            let left = min(displayCrop.left ?? 0, displayCrop.right ?? 1)
            let right = max(displayCrop.left ?? 0, displayCrop.right ?? 1)
            let top = min(displayCrop.top ?? 0, displayCrop.bottom ?? 1)
            let bottom = max(displayCrop.top ?? 0, displayCrop.bottom ?? 1)
            let vpW = max(right - left, 0.0001)
            let vpH = max(bottom - top, 0.0001)
            let centerX = (left + right) / 2
            let centerY = (top + bottom) / 2
            let radians = (displayCrop.angle ?? 0) * .pi / 180.0
            snapshotParams.viewportOrigin = SIMD2<Float>(Float(left), Float(top))
            snapshotParams.viewportSize = SIMD2<Float>(Float(vpW), Float(vpH))
            snapshotParams.viewportCenter = SIMD2<Float>(Float(centerX), Float(centerY))
            snapshotParams.viewportRotation = Float(radians)
            snapshotParams.cropHalfExtent = SIMD2<Float>(0.5, 0.5)
            snapshotParams.watermarkFrame = 1
        } else {
            snapshotParams.viewportOrigin = .zero
            snapshotParams.viewportSize = SIMD2<Float>(1.0, 1.0)
            snapshotParams.viewportCenter = SIMD2<Float>(0.5, 0.5)
            snapshotParams.viewportRotation = 0
            snapshotParams.cropHalfExtent = SIMD2<Float>(0.5, 0.5)
            snapshotParams.watermarkFrame = 0
        }

        // Recompute watermark half-extents for the snapshot's output aspect when cropped while
        // the live preview is currently uncropped; `encodeEditPass` snapshots the buffer inline
        // via `setBytes`, so restoring immediately after encoding keeps live preview intact.
        let snapshotWatermarkSize = MTLSize(width: outputWidth, height: outputHeight, depth: 1)
        let savedWatermarkSize = cachedWatermarkImageSize
        let needsTemporaryWatermarkResize = displayCrop != nil
            && !activeDisplayWatermarkLayers.isEmpty
            && (savedWatermarkSize.width != outputWidth || savedWatermarkSize.height != outputHeight)
        if needsTemporaryWatermarkResize {
            _ = refreshWatermarkParams(activeDisplayWatermarkLayers, imageSize: snapshotWatermarkSize)
        }
        defer {
            if needsTemporaryWatermarkResize {
                _ = refreshWatermarkParams(activeDisplayWatermarkLayers, imageSize: savedWatermarkSize)
            }
        }

        guard encodeRenderGraph(
            source: source,
            destination: outTexture,
            baseParams: snapshotParams,
            workingInOutputFrame: displayCrop != nil,
            commandBuffer: commandBuffer,
            reuseIntermediates: !dedicatedTexture
        ) else { return nil }
        return (commandBuffer, outTexture, outputWidth, outputHeight)
    }

    nonisolated private static func materializeSnapshotCGImage(
        from outTexture: MTLTexture,
        width outputWidth: Int,
        height outputHeight: Int,
        isHDR: Bool
    ) -> CGImage? {
        let bytesPerRow = outputWidth * 8
        let byteCount = bytesPerRow * outputHeight
        var pixelData = Data(count: byteCount)
        var peakHeadroom: Float = 1.0
        pixelData.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            outTexture.getBytes(
                baseAddress,
                bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, outputWidth, outputHeight),
                mipmapLevel: 0
            )
            // Compute exact peak RGB headroom via monotonic IEEE-754 Float16 UInt16 ordering
            // (0x3C00 = 1.0, 0x7C00 = +inf) so headroom matches `createDisplayCGImage` identically
            // and never shifts display rendering mode between live and settled comparison panes.
            let rawHalfBits = rawBuffer.bindMemory(to: UInt16.self)
            let count = rawHalfBits.count
            var maxBits: UInt16 = 0x3C00 // Float16(1.0)
            var idx = 0
            while idx + 2 < count {
                let r = rawHalfBits[idx]
                if r > maxBits && r < 0x7C00 { maxBits = r }
                let g = rawHalfBits[idx + 1]
                if g > maxBits && g < 0x7C00 { maxBits = g }
                let b = rawHalfBits[idx + 2]
                if b > maxBits && b < 0x7C00 { maxBits = b }
                idx += 4
            }
            if maxBits > 0x3C00 {
                peakHeadroom = Float(Float16(bitPattern: maxBits))
            }
        }

        guard let provider = CGDataProvider(data: pixelData as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder16Little.rawValue
        )
        guard let cgImage = CGImage(
            width: outputWidth,
            height: outputHeight,
            bitsPerComponent: 16,
            bitsPerPixel: 64,
            bytesPerRow: bytesPerRow,
            space: Self.colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else { return nil }

        if #available(macOS 15.0, *), isHDR, peakHeadroom > 1.0 {
            return CGImageCreateCopyWithContentHeadroom(peakHeadroom, cgImage) ?? cgImage
        }
        return cgImage
    }

    /// Fast GPU snapshot directly from the already-uploaded `sourceTexture` and live `paramsBuffer`
    /// for interactive Develop comparison rendering, avoiding Core Image re-upload and per-frame
    /// texture reallocation. Preserves the live MTKView's stored viewport state untouched.
    nonisolated func renderLiveSnapshotCGImage(
        crop: CameraRawCrop?,
        exifOrientation: Int,
        maxLongEdge: Int,
        isHDR: Bool
    ) -> CGImage? {
        guard let encoded = encodeLiveSnapshot(
            crop: crop,
            exifOrientation: exifOrientation,
            maxLongEdge: maxLongEdge,
            dedicatedTexture: false
        ) else { return nil }
        encoded.commandBuffer.commit()
        encoded.commandBuffer.waitUntilCompleted()
        guard encoded.commandBuffer.status == .completed else { return nil }
        return Self.materializeSnapshotCGImage(
            from: encoded.texture,
            width: encoded.width,
            height: encoded.height,
            isHDR: isHDR
        )
    }

    /// Encodes the live snapshot on the state executor, then awaits GPU completion and performs
    /// texture readback + peak-headroom scanning off the main thread so interactive Develop Compare
    /// drags never block `@MainActor`.
    nonisolated func renderLiveSnapshotCGImageAsync(
        crop: CameraRawCrop?,
        exifOrientation: Int,
        maxLongEdge: Int,
        isHDR: Bool
    ) async -> CGImage? {
        guard let encoded = encodeLiveSnapshot(
            crop: crop,
            exifOrientation: exifOrientation,
            maxLongEdge: maxLongEdge,
            dedicatedTexture: true
        ) else { return nil }
        let commandBuffer = encoded.commandBuffer
        let textureHandle = StableMetalHandle(resource: encoded.texture)
        let width = encoded.width
        let height = encoded.height
        return await withCheckedContinuation { continuation in
            commandBuffer.addCompletedHandler { completed in
                guard completed.status == .completed else {
                    continuation.resume(returning: nil)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    let image = Self.materializeSnapshotCGImage(
                        from: textureHandle.resource,
                        width: width,
                        height: height,
                        isHDR: isHDR
                    )
                    continuation.resume(returning: image)
                }
            }
            commandBuffer.commit()
        }
    }

    nonisolated private func encodeLiveFrame(
        destination: MTLTexture,
        drawableSize: CGSize,
        useNearestNeighbor: Bool,
        commandBuffer: MTLCommandBuffer
    ) -> Bool {
        guard let source = sourceTexture,
              let buffer = paramsBufferHandle.resource else { return false }

        let w = Int(drawableSize.width)
        let shouldLogDrawableSize = updateLiveState { state in
            guard state.lastLoggedDrawableWidth != w else { return false }
            state.lastLoggedDrawableWidth = w
            return true
        }
        if shouldLogDrawableSize {
            metalPipelineLog.debug("Metal render: \(w)×\(Int(drawableSize.height)) (source: \(source.width)×\(source.height))")
        }

        // Stretch-to-fill: parent SwiftUI .frame() already handles aspect ratio.
        let srcW = Float(source.width)
        let srcH = Float(source.height)
        let dstW = Float(drawableSize.width)
        let dstH = Float(drawableSize.height)

        let scaleX = dstW / srcW
        let scaleY = dstH / srcH

        let ptr = buffer.contents().bindMemory(to: EditParams.self, capacity: 1)
        ptr.pointee.scale = SIMD2<Float>(scaleX, scaleY)
        ptr.pointee.sourceSize = SIMD2<Float>(srcW, srcH)
        ptr.pointee.drawableSize = SIMD2<Float>(dstW, dstH)
        ptr.pointee.useNearestNeighbor = useNearestNeighbor ? 1 : 0

        guard encodeRenderGraph(
            source: source,
            destination: destination,
            baseParams: ptr.pointee,
            workingInOutputFrame: ptr.pointee.watermarkFrame == 1,
            commandBuffer: commandBuffer,
            reuseIntermediates: true
        ) else { return false }

        return true
    }

    // MARK: - White Balance

    /// Extracts the effective color transform by rendering basis vectors through CITemperatureAndTint.
    /// Caches the result — only recomputes when temperature/tint values actually change.
    nonisolated private func computeWhiteBalanceMatrix(settings: CameraRawSettings) -> simd_float3x3? {
        withExecutorOwnedCacheState { cacheState in
            if settings.whiteBalance == "As Shot" {
                cacheState.cachedWBKey = nil
                cacheState.cachedWBMatrix = nil
                return nil
            }

            let reference = whiteBalanceReference.snapshot()
            guard let target = settings.resolvedWhiteBalanceTarget(
                absoluteDefaultTemperature: reference.temperature,
                absoluteDefaultTint: reference.tint
            ) else {
                cacheState.cachedWBKey = nil
                cacheState.cachedWBMatrix = nil
                return nil
            }

            // Return cached matrix if temperature/tint and as-shot reference haven't changed
            if let key = cacheState.cachedWBKey,
               key.0 == target.temperature, key.1 == target.tint,
               key.2 == reference.temperature, key.3 == reference.tint {
                return cacheState.cachedWBMatrix
            }

            let matrix = extractWBMatrix(
                temperature: target.temperature,
                tint: target.tint,
                reference: reference
            )
            cacheState.cachedWBKey = (
                target.temperature,
                target.tint,
                reference.temperature,
                reference.tint
            )
            cacheState.cachedWBMatrix = matrix
            return matrix
        }
    }

    nonisolated private func extractWBMatrix(
        temperature: Double,
        tint: Double,
        reference: (temperature: Double, tint: Double)? = nil
    ) -> simd_float3x3 {
        // Pure-CPU Bradford chromatic adaptation matching CITemperatureAndTint without any
        // GPU→CPU readback stall during 120 Hz slider drags or eyedropper solves.
        let targetReference = reference ?? whiteBalanceReference.snapshot()
        return BradfordWhiteBalance.matrix(
            temperature: temperature,
            tint: tint,
            reference: targetReference
        )
    }

    /// White-balance eyedropper: solves for the (temperature, tint) that renders the
    /// supplied linear extended-sRGB color neutral under the current as-shot reference.
    /// `rgb` is the averaged source-pixel value the user clicked/dragged over (sampled
    /// BEFORE the WB matrix, matching how Camera Raw's eyedropper works on the underlying
    /// data, so the same patch always yields the same WB regardless of the current slider
    /// position). Returns absolute Kelvin (clamped to the representable 2000–50000 K range)
    /// and tint (−150…150), or nil for a degenerate (near-black) sample. Coarse-to-fine
    /// grid over a log-temperature / linear-tint space minimizing post-transform chroma.
    ///
    /// Candidates are evaluated with `extractWBMatrix` — the SAME linearized 3×3 the live
    /// pipeline applies in the shader — not by pushing the colour through CITemperatureAndTint
    /// directly. CITemperatureAndTint is not a pure linear matrix, so the two diverge for
    /// bright samples; matching the pipeline's matrix is what makes the solved WB actually
    /// neutralise the displayed pixel (a single-colour render left a green cast on highlights).
    nonisolated func solveWhiteBalance(forNeutralLinearRGB rgb: SIMD3<Float>) -> (temperature: Double, tint: Double)? {
        guard max(rgb.x, max(rgb.y, rgb.z)) > 1e-5 else { return nil }
        let sample = rgb
        let reference = whiteBalanceReference.snapshot()

        // Search floor sits ABOVE CITemperatureAndTint's 2000 K identity clamp: at that floor
        // the matrix is rank-deficient and can map a mild-cast sample *exactly* to grey (chroma
        // 0), beating any well-behaved interior matrix — so near-neutral picks railed to 2000 K.
        // 2500 K stays clear of the degenerate edge while still covering real tungsten (~2800 K+);
        // the final value is clamped to the representable range by the caller.
        let logMin = log(2500.0), logMax = log(50000.0)
        let logNeutral = log(6500.0)
        let logSpan = log(50000.0) - log(2000.0)
        // Regularization toward neutral. Among candidates that neutralize comparably, prefer the
        // smallest correction (as ACR does) — this also stops a degenerate near-zero chroma from
        // winning over a sane interior solution. λ is far below any real cast's chroma gradient,
        // so genuine tungsten/shade corrections are unaffected.
        let lambda: Float = 0.006

        // Matrix-transformed chroma (0 when R == G == B) plus the neutral regularizer.
        func cost(_ temp: Double, _ tint: Double) -> Float {
            let o = extractWBMatrix(temperature: temp, tint: tint, reference: reference) * sample
            let mean = (o.x + o.y + o.z) / 3
            guard mean > 1e-6 else { return .greatestFiniteMagnitude }
            let dr = o.x - o.y, db = o.z - o.y
            let chroma = (dr * dr + db * db) / (mean * mean)
            let dLogT = Float((log(temp) - logNeutral) / logSpan)
            let nTint = Float(tint / 150)
            return chroma + lambda * (dLogT * dLogT + nTint * nTint)
        }

        var bestTemp = 6500.0, bestTint = 0.0
        var loLogT = logMin, hiLogT = logMax
        var loTint = -150.0, hiTint = 150.0

        // Decreasing grid resolution per pass: a coarse global sweep, then two refinements
        // that zoom into a ±1-step window around the running best.
        let passes: [(temp: Int, tint: Int)] = [(14, 14), (8, 8), (8, 8)]
        for grid in passes {
            var bestCost = Float.greatestFiniteMagnitude
            for i in 0...grid.temp {
                let temp = exp(loLogT + (hiLogT - loLogT) * Double(i) / Double(grid.temp))
                for j in 0...grid.tint {
                    let tint = loTint + (hiTint - loTint) * Double(j) / Double(grid.tint)
                    let c = cost(temp, tint)
                    if c < bestCost {
                        bestCost = c; bestTemp = temp; bestTint = tint
                    }
                }
            }
            let tStep = (hiLogT - loLogT) / Double(grid.temp)
            let nStep = (hiTint - loTint) / Double(grid.tint)
            loLogT = max(logMin, log(bestTemp) - tStep); hiLogT = min(logMax, log(bestTemp) + tStep)
            loTint = max(-150, bestTint - nStep); hiTint = min(150, bestTint + nStep)
        }
        return (bestTemp, bestTint)
    }

    /// Kept for source compatibility with develop session warmup hooks.
    /// White balance now runs via pure-CPU `BradfordWhiteBalance`, so Core Image
    /// `CITemperatureAndTint` JIT compilation is no longer needed on startup.
    nonisolated func warmupCIContext() {
        _ = BradfordWhiteBalance.matrix(temperature: 5000, tint: 10, reference: (6500, 0))
    }

    /// Starts an image-scoped publication lifetime and clears the previous editor/mirror texture
    /// under the same lock consulted by worker uploads.
    nonisolated func beginSourceImageSession(_ sessionGeneration: UInt64) {
        preconditionOnStateExecutor()
        // A foreground source transition permits adjacent-image work again after memory pressure.
        // Resuming here, rather than inside texture construction, prevents a rejected stale upload
        // from re-enabling speculative work for an obsolete image. `resume()` also advances the
        // permit generation, so a precache still running for the previous image's neighbours
        // can no longer commit its GPU work or publish into the cache.
        speculativePrecacheGate.resume()
        releaseImageScopedScratch()
        sourcePublicationGate.beginSession(sessionGeneration) { [self] in
            setSourceTexture(nil)
            mirror?.setSourceTexture(nil)
        }
    }

    nonisolated func beginSourceImagePublication(_ sessionGeneration: UInt64) {
        preconditionOnStateExecutor()
        sourcePublicationGate.replaceGeneration(sessionGeneration)
    }

    nonisolated func clearSourceTexture() {
        preconditionOnStateExecutor()
        releaseImageScopedScratch()
        sourcePublicationGate.invalidate { [self] in
            setSourceTexture(nil)
            mirror?.setSourceTexture(nil)
        }
    }

    /// Share this pipeline's current source texture with another pipeline (by
    /// reference — no copy). Used to seed the clean-feed mirror when it is enabled
    /// mid-edit, after the source texture has already been uploaded.
    nonisolated func shareSourceTexture(with other: MetalEditPipeline) {
        preconditionOnStateExecutor()
        other.preconditionOnStateExecutor()
        let source = sourceState.snapshot()
        other.setSourceTexture(source.texture, orientation: source.orientation)
    }

    // MARK: - Viewport

    /// Update viewport parameters for zoom/pan rendering.
    /// The viewport defines which region of the source texture is visible in the drawable.
    /// At zoomScale=1 and offset=zero, the full source is shown with aspect-fit letterboxing.
    nonisolated func updateViewport(
        zoomScale: CGFloat,
        offset: CGSize,
        containerSize: CGSize,
        imageSize: CGSize
    ) {
        preconditionOnStateExecutor()
        guard let buffer = paramsBufferHandle.resource else { return }
        guard containerSize.width > 0, containerSize.height > 0,
              imageSize.width > 0, imageSize.height > 0 else { return }

        let imageAspect = imageSize.width / imageSize.height
        let containerAspect = containerSize.width / containerSize.height

        // Viewport size in normalized source coordinates.
        // At zoom=1, the entire source is visible; at zoom=2, half per axis.
        // Adjust for aspect ratio mismatch so letterboxing is rendered by the shader.
        let vpW: CGFloat
        let vpH: CGFloat
        if containerAspect > imageAspect {
            // Container is wider than image: letterbox sides
            vpH = 1.0 / zoomScale
            vpW = (1.0 / zoomScale) * (containerAspect / imageAspect)
        } else {
            // Container is taller than image: letterbox top/bottom
            vpW = 1.0 / zoomScale
            vpH = (1.0 / zoomScale) * (imageAspect / containerAspect)
        }

        // Convert pan offset from SwiftUI points to normalized source coordinates.
        // fittedSize is the image size in view points at zoom=1.
        let fittedScale = min(containerSize.width / imageSize.width,
                              containerSize.height / imageSize.height)
        let fittedWidth = imageSize.width * fittedScale
        let fittedHeight = imageSize.height * fittedScale

        let offsetNormX = offset.width / (fittedWidth * zoomScale)
        let offsetNormY = offset.height / (fittedHeight * zoomScale)

        // Viewport center: (0.5, 0.5) = source center, shifted by pan offset
        let originX = 0.5 - offsetNormX - vpW / 2
        let originY = 0.5 - offsetNormY - vpH / 2

        // Zoom/pan viewport is axis-aligned — clear any crop straighten rotation + mask.
        let viewport = ViewportStateSnapshot(
            origin: SIMD2<Float>(Float(originX), Float(originY)),
            size: SIMD2<Float>(Float(vpW), Float(vpH)),
            center: SIMD2<Float>(Float(originX + vpW / 2), Float(originY + vpH / 2)),
            rotation: 0,
            cropHalfExtent: SIMD2<Float>(0.5, 0.5)
        )
        replaceViewportState(with: viewport)
        cachedWatermarkFrame = 0
        let watermarkReferenceSize = sourceTextureSize ?? imageSize
        cachedWatermarkImageSize = MTLSize(
            width: max(1, Int(watermarkReferenceSize.width.rounded())),
            height: max(1, Int(watermarkReferenceSize.height.rounded())),
            depth: 1
        )

        let ptr = buffer.contents().bindMemory(to: EditParams.self, capacity: 1)
        ptr.pointee.viewportOrigin = viewport.origin
        ptr.pointee.viewportSize = viewport.size
        ptr.pointee.viewportCenter = viewport.center
        ptr.pointee.viewportRotation = viewport.rotation
        ptr.pointee.cropHalfExtent = viewport.cropHalfExtent
        ptr.pointee.watermarkFrame = cachedWatermarkFrame
        if !activeDisplayWatermarkLayers.isEmpty {
            refreshWatermarkParams(activeDisplayWatermarkLayers, imageSize: cachedWatermarkImageSize)
        }
    }

    /// Clean-feed crop viewport. Renders only the confirmed crop region (with straighten
    /// rotation), aspect-fit to the secondary display. Mirrors the editor's own crop
    /// geometry (`EditWorkspaceView.cropFittedImageRect`): the stored region is the upright
    /// crop rectangle, so its dimensions are the actual crop dimensions; those are fit to the
    /// container, and the shader rotates sampling around the crop center. Crop edges are
    /// normalized [0,1] in display-oriented source coords (top-left origin), matching the
    /// editor's `activeCrop`.
    nonisolated func updateCropViewport(
        containerSize: CGSize,
        imageSize: CGSize,
        cropLeft: Double,
        cropTop: Double,
        cropRight: Double,
        cropBottom: Double,
        angleDegrees: Double,
        zoomScale: CGFloat = 1.0,
        offset: CGSize = .zero,
        handlePadding: CGFloat = 0
    ) {
        preconditionOnStateExecutor()
        guard let buffer = paramsBufferHandle.resource else { return }
        guard containerSize.width > 0, containerSize.height > 0,
              imageSize.width > 0, imageSize.height > 0 else { return }

        let imgW = Double(imageSize.width)
        let imgH = Double(imageSize.height)

        // The stored region is the upright crop rectangle, so its dimensions are the actual
        // (straightened) crop dimensions directly.
        let actualW = max((cropRight - cropLeft), 0.0001) * imgW
        let actualH = max((cropBottom - cropTop), 0.0001) * imgH
        let centerX = (cropLeft + cropRight) / 2
        let centerY = (cropTop + cropBottom) / 2

        // Fit the actual crop into the container (identical to cropFittedImageRect's baseScale).
        let radians = angleDegrees * .pi / 180.0

        let availW = max(Double(containerSize.width - handlePadding * 2), 1)
        let availH = max(Double(containerSize.height - handlePadding * 2), 1)
        let fitScale = min(availW / max(actualW, 1),
                           availH / max(actualH, 1)) * max(Double(zoomScale), 0.0001)
        guard fitScale > 0 else { return }

        // The source region (in pixels) that maps to the full drawable — larger than the
        // crop by the letterbox margin.
        let visiblePxW = Double(containerSize.width) / fitScale
        let visiblePxH = Double(containerSize.height) / fitScale
        let vpW = visiblePxW / imgW
        let vpH = visiblePxH / imgH

        let offsetPxX = Double(offset.width) / fitScale
        let offsetPxY = Double(offset.height) / fitScale
        let cosA = cos(radians)
        let sinA = sin(radians)
        let rotatedOffsetX = offsetPxX * cosA - offsetPxY * sinA
        let rotatedOffsetY = offsetPxX * sinA + offsetPxY * cosA
        let viewportCenterX = centerX - rotatedOffsetX / imgW
        let viewportCenterY = centerY - rotatedOffsetY / imgH

        // The crop occupies the central (actual·fitScale / container) fraction of the
        // drawable; the rest is letterbox margin that must be masked to the background.
        let cropHalfX = (actualW * fitScale) / (2 * Double(containerSize.width))
        let cropHalfY = (actualH * fitScale) / (2 * Double(containerSize.height))
        let viewport = ViewportStateSnapshot(
            origin: SIMD2<Float>(Float(viewportCenterX - vpW / 2), Float(viewportCenterY - vpH / 2)),
            size: SIMD2<Float>(Float(vpW), Float(vpH)),
            center: SIMD2<Float>(Float(viewportCenterX), Float(viewportCenterY)),
            rotation: Float(radians),
            cropHalfExtent: SIMD2<Float>(Float(cropHalfX), Float(cropHalfY))
        )
        replaceViewportState(with: viewport)
        cachedWatermarkFrame = 1
        cachedWatermarkImageSize = MTLSize(
            width: max(1, Int(actualW.rounded())),
            height: max(1, Int(actualH.rounded())),
            depth: 1
        )

        let ptr = buffer.contents().bindMemory(to: EditParams.self, capacity: 1)
        ptr.pointee.viewportOrigin = viewport.origin
        ptr.pointee.viewportSize = viewport.size
        ptr.pointee.viewportCenter = viewport.center
        ptr.pointee.viewportRotation = viewport.rotation
        ptr.pointee.cropHalfExtent = viewport.cropHalfExtent
        ptr.pointee.watermarkFrame = cachedWatermarkFrame
        if !activeDisplayWatermarkLayers.isEmpty {
            refreshWatermarkParams(activeDisplayWatermarkLayers, imageSize: cachedWatermarkImageSize)
        }
    }

    // MARK: - Texture Pre-Caching

    /// Drops adjacent-image textures decoded ahead of navigation (keyed by URL only), e.g. after
    /// the RAW decode profile changes so neighbours aren't shown with the old decode.
    /// Takes a speculative-precache permit before the (slow) decode starts. Passing it to
    /// `precacheTexture` makes a decode-settings change or navigation that happens *during*
    /// the decode reject the result, not only one that happens during the GPU upload.
    nonisolated func beginSpeculativePrecache() -> UInt64? {
        speculativePrecacheGate.begin()
    }

    nonisolated func discardSpeculativeTextures() {
        // Reject in-flight precaches first: they decoded with the previous settings and would
        // otherwise repopulate the cache right after this purge.
        speculativePrecacheGate.invalidateInFlight()
        speculativeTextureCacheState.removeAll()
    }

    nonisolated func discardSpeculativeTexture(for url: URL) {
        speculativeTextureCacheState.remove(for: url)
    }

    /// Pre-render a CIImage to a Metal texture and cache it by URL.
    /// Call from a background task for adjacent images (prev/next).
    /// `exifOrientation` / `decodeMaxPixelSize` / `rawDecodeProfile` describe the decode that
    /// produced `ciImage`; `applyCachedTexture` promotes the texture only for a request with
    /// the same values. Navigating away cancels the precache task; cancellation is checked
    /// before any GPU work.
    nonisolated func precacheTexture(
        for url: URL,
        ciImage: CIImage,
        neutralTemperature: Float = 6500,
        neutralTint: Float = 0,
        exifOrientation: Int = 1,
        decodeMaxPixelSize: CGFloat? = nil,
        rawDecodeProfile: RAWDecodeProfile? = nil,
        permit: UInt64? = nil
    ) {
        guard !Task.isCancelled else { return }
        let extent = ciImage.extent
        guard extent.width > 0,
              extent.height > 0,
              let precachePermit = permit ?? speculativePrecacheGate.begin(),
              speculativePrecacheGate.isValid(precachePermit) else { return }

        let width = Int(extent.width)
        let height = Int(extent.height)
        let sourcePixelSize = CGSize(width: width, height: height)
        let prefetchLimit = imageMemoryCoordinator.prefetchItemLimit(
            for: .developSpeculative,
            sourcePixelSize: sourcePixelSize,
            bytesPerPixel: 8,
            maximum: 3
        )
        guard prefetchLimit > 0 else {
            speculativeTextureCacheState.removeAll()
            return
        }
        speculativeTextureCacheState.configure(
            countLimit: prefetchLimit,
            totalCostLimit: imageMemoryCoordinator.adaptiveLimit(
                for: .developSpeculative,
                sourcePixelSize: sourcePixelSize,
                bytesPerPixel: 8
            )
        )
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: true
        )
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private

        guard let texture = device.makeTexture(descriptor: desc),
              let commandBuffer = precacheQueue.makeCommandBuffer() else { return }

        let destination = CIRenderDestination(
            width: width, height: height, pixelFormat: .rgba16Float,
            commandBuffer: commandBuffer, mtlTextureProvider: { texture }
        )
        destination.isFlipped = true
        destination.colorSpace = Self.colorSpace

        let translated = ciImage.transformed(by: CGAffineTransform(
            translationX: -extent.origin.x, y: -extent.origin.y
        ))

        do {
            try precacheCIContext.startTask(
                toRender: translated,
                from: CGRect(x: 0, y: 0, width: width, height: height),
                to: destination, at: .zero
            )
        } catch { return }

        // Encode mipmaps onto the same command buffer (single commit + single wait).
        if texture.mipmapLevelCount > 1,
           let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
        }

        guard !Task.isCancelled, speculativePrecacheGate.isValid(precachePermit) else { return }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed else { return }
        guard !Task.isCancelled, speculativePrecacheGate.isValid(precachePermit) else { return }
        let levelZeroCost = width.multipliedReportingOverflow(by: height).partialValue
            .multipliedReportingOverflow(by: 8).partialValue
        let textureCost = levelZeroCost.multipliedReportingOverflow(by: 4).partialValue / 3
        _ = speculativePrecacheGate.commitIfValid(precachePermit) {
            speculativeTextureCacheState.insert(
                MTLTextureWrapper(
                    texture,
                    neutralTemperature: neutralTemperature,
                    neutralTint: neutralTint,
                    exifOrientation: exifOrientation,
                    decodeMaxPixelSize: decodeMaxPixelSize,
                    rawDecodeProfile: rawDecodeProfile
                ),
                for: url,
                cost: textureCost
            )
        }
    }

    /// Parks the outgoing screen-resolution `sourceTexture` into the speculative cache on
    /// image navigation so stepping backward (`B → A`) is an instant GPU hit and `precacheAdjacent`
    /// doesn't immediately waste a full RAW decode re-decoding the photo we just left.
    nonisolated func parkCurrentSourceInSpeculativeCache(
        for url: URL,
        neutralTemperature: Float,
        neutralTint: Float,
        exifOrientation: Int,
        decodeMaxPixelSize: CGFloat,
        rawDecodeProfile: RAWDecodeProfile? = nil
    ) {
        preconditionOnStateExecutor()
        guard let texture = sourceTexture,
              let permit = speculativePrecacheGate.begin() else { return }
        let width = texture.width
        let height = texture.height
        let sourcePixelSize = CGSize(width: width, height: height)
        let prefetchLimit = imageMemoryCoordinator.prefetchItemLimit(
            for: .developSpeculative,
            sourcePixelSize: sourcePixelSize,
            bytesPerPixel: 8,
            maximum: 3
        )
        guard prefetchLimit > 0 else { return }
        speculativeTextureCacheState.configure(
            countLimit: prefetchLimit,
            totalCostLimit: imageMemoryCoordinator.adaptiveLimit(
                for: .developSpeculative,
                sourcePixelSize: sourcePixelSize,
                bytesPerPixel: 8
            )
        )
        let levelZeroCost = width.multipliedReportingOverflow(by: height).partialValue
            .multipliedReportingOverflow(by: 8).partialValue
        let textureCost = levelZeroCost.multipliedReportingOverflow(by: 4).partialValue / 3
        _ = speculativePrecacheGate.commitIfValid(permit) {
            speculativeTextureCacheState.insert(
                MTLTextureWrapper(
                    texture,
                    neutralTemperature: neutralTemperature,
                    neutralTint: neutralTint,
                    exifOrientation: exifOrientation,
                    decodeMaxPixelSize: decodeMaxPixelSize,
                    rawDecodeProfile: rawDecodeProfile
                ),
                for: url,
                cost: textureCost
            )
        }
    }

    nonisolated func hasCachedTexture(
        for url: URL,
        exifOrientation: Int = 1,
        decodeMaxPixelSize: CGFloat? = nil,
        rawDecodeProfile: RAWDecodeProfile? = nil
    ) -> Bool {
        speculativeTextureCacheState.contains(
            url: url,
            exifOrientation: exifOrientation,
            decodeMaxPixelSize: decodeMaxPixelSize,
            rawDecodeProfile: rawDecodeProfile
        )
    }

    /// Promote a pre-cached texture to sourceTexture. Returns as-shot WB on hit, nil on miss.
    /// `exifOrientation` is the orientation the caller needs baked into the pixels,
    /// `decodeMaxPixelSize` the decode size it would request, and `rawDecodeProfile` the
    /// effective RAW decode profile; an entry precached for different parameters is dropped
    /// as a miss, so a hit is interchangeable with the foreground decode it replaces.
    nonisolated func applyCachedTexture(
        for url: URL,
        exifOrientation: Int = 1,
        decodeMaxPixelSize: CGFloat? = nil,
        rawDecodeProfile: RAWDecodeProfile? = nil
    ) -> (neutralTemperature: Float, neutralTint: Float)? {
        preconditionOnStateExecutor()
        guard let wrapper = speculativeTextureCacheState.take(for: url),
              wrapper.exifOrientation == exifOrientation,
              wrapper.decodeMaxPixelSize == decodeMaxPixelSize,
              wrapper.rawDecodeProfile == rawDecodeProfile else { return nil }
        setSourceTexture(wrapper.texture, orientation: exifOrientation)
        mirror?.setSourceTexture(wrapper.texture, orientation: exifOrientation)
        return (neutralTemperature: wrapper.neutralTemperature, neutralTint: wrapper.neutralTint)
    }

    /// The current source texture as a Sendable handle, for `readBackSourceTexture`. Taken on
    /// the state executor so a later zoom upgrade cannot change which pixels are read back.
    nonisolated func sourceTextureHandle() -> MTLTextureWrapper? {
        preconditionOnStateExecutor()
        return sourceTexture.map { MTLTextureWrapper($0) }
    }

    /// CPU-backed copy of an uploaded source texture for the Core Image consumers of the
    /// Develop source (CPU scope fallback, WB eyedropper sampling, AI-mask input, comparison,
    /// before/mute fallback). Reading back the already-decoded GPU pixels replaces a second
    /// render of the lazy decode graph, so a navigation demosaics once. The texture holds
    /// rgba16Float extended-linear-sRGB pixels, the same format and space the previous
    /// `DevelopSourceDecodeService.materialize` produced. Applies the same >1.5x size cap.
    /// Worker-safe: the texture is immutable once published and `ciContext` is thread-safe.
    nonisolated func readBackSourceTexture(_ handle: MTLTextureWrapper, maxPixelSize: CGFloat) -> CGImage? {
        guard !Task.isCancelled,
              let textureImage = CIImage(mtlTexture: handle.texture, options: [.colorSpace: Self.colorSpace])
        else { return nil }
        // Source uploads render with `isFlipped`, i.e. row 0 is the image top.
        var image = textureImage.oriented(.downMirrored)
        let extent = image.extent
        let maxDimension = max(extent.width, extent.height)
        if maxDimension > maxPixelSize * 1.5 {
            let scale = maxPixelSize / maxDimension
            image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        guard !Task.isCancelled else { return nil }
        return ciContext.createCGImage(
            image,
            from: image.extent,
            format: .RGBAh,
            colorSpace: Self.colorSpace
        )
    }

    // MARK: - Offscreen Rendering

    /// Renders adjustments via the Metal compute shader and returns the result as CIImage.
    /// `outputSize` is primarily useful for exercising the live preview's downsampled footprint;
    /// nil preserves the source dimensions used by normal offscreen/export callers.
    /// Synchronous entry: serializes on the offscreen executor and **blocks** the caller until
    /// the render completes. Safe, but from an async context prefer `renderOffscreenAsync` so the
    /// caller suspends rather than tying up a cooperative-pool thread across the GPU wait.
    nonisolated static func renderOffscreen(
        source: CIImage,
        settings: CameraRawSettings?,
        exifOrientation: Int = 1,
        outputSize: CGSize? = nil
    ) -> CIImage? {
        laneOffscreenRenderer.render(
            source: source,
            settings: settings,
            exifOrientation: exifOrientation,
            cropToOutput: false,
            outputSize: outputSize
        )
    }

    /// Renders the confirmed crop directly, so watermark coordinates and margins resolve
    /// against the cropped output frame instead of the full source image.
    nonisolated static func renderOffscreenCropped(
        source: CIImage,
        settings: CameraRawSettings?,
        exifOrientation: Int = 1
    ) -> CIImage? {
        laneOffscreenRenderer.render(
            source: source,
            settings: settings,
            exifOrientation: exifOrientation,
            cropToOutput: true
        )
    }

    /// Asynchronous entry: runs the render on the offscreen executor and **suspends** the caller
    /// while it executes, so the blocking GPU wait happens on the dedicated render thread and
    /// never starves Swift concurrency's cooperative thread pool. Prefer this from any `Task`.
    ///
    /// Honors cancellation: because the queue is FIFO and unbounded, a cancelled job (e.g. a
    /// prefetch the user navigated past) would otherwise still run its full GPU render once it
    /// reached the head, letting a backlog of stale renders starve the foreground. We instead
    /// short-circuit such jobs when they dequeue. Cancellation during a GPU wait discards the
    /// completed pixels after the command buffer has finished and released reusable state.
    nonisolated static func renderOffscreenAsync(
        source: CIImage,
        settings: CameraRawSettings?,
        exifOrientation: Int = 1
    ) async -> CIImage? {
        await laneOffscreenRenderer.renderAsync(
            source: source,
            settings: settings,
            exifOrientation: exifOrientation,
            cropToOutput: false
        )
    }

    /// Async sibling of `renderOffscreenCropped`.
    nonisolated static func renderOffscreenCroppedAsync(
        source: CIImage,
        settings: CameraRawSettings?,
        exifOrientation: Int = 1
    ) async -> CIImage? {
        await laneOffscreenRenderer.renderAsync(
            source: source,
            settings: settings,
            exifOrientation: exifOrientation,
            cropToOutput: true
        )
    }

    /// The actual render. Assumes it is running on the executor recorded in `stateExecutor` (the owner of
    /// the shared pipeline's mutable LUT/params/WB-cache state); never call it directly off-queue.
    /// Uses the exact same shader as the live preview: LUT, vibrance, saturation,
    /// white balance, and highlight desaturation. No CIFilter approximation.
    nonisolated private func renderOffscreenSerial(
        source: CIImage?,
        settings: CameraRawSettings?,
        exifOrientation: Int = 1,
        cropToOutput: Bool = false,
        outputSize: CGSize? = nil
    ) -> CIImage? {
        preconditionOnStateExecutor()
        // This engine lives for the whole process. The returned CIImage only references the
        // output texture (the compute pass has completed by then), so every mask/watermark/
        // scratch texture can be released as soon as this render returns.
        defer { releaseTransientRenderResources() }
        guard let source else { return nil }
        guard var settings, !Self.isIdentitySettings(settings) else { return nil }
        // `source` is display-oriented but mask geometry is sensor-frame —
        // transform before the params upload (the ephemeral pipeline has no
        // source texture of its own, so updateParams can't do it there).
        if source.extent.height > 0 {
            settings = settings
                .masksTransformedForDisplay(
                    orientation: exifOrientation,
                    displayAspect: source.extent.width / source.extent.height
                )
                .watermarksTransformedForDisplay(orientation: exifOrientation)
        }
        let maskCount = settings.localAdjustments?.filter(\.enabled).count ?? 0
        if maskCount > 0 {
            metalPipelineLog.info("renderOffscreen: \(maskCount) mask(s) in settings")
        }

        let originalExtent = source.extent
        guard originalExtent.width > 0, originalExtent.height > 0 else { return nil }

        // Reuse this executor-owned device/queue/CIContext/pipeline-state.
        let renderDevice = device
        let renderQueue = commandQueue
        let pipeline = self

        // OOM / Metal-limit guard: cap to the device's max 2D texture dimension. Stitched
        // panoramas and other oversized inputs would otherwise fail texture allocation or
        // exhaust memory. Downscaling here keeps the export fully edited (masks/HSL included)
        // rather than crashing or silently dropping to the CIFilter fallback.
        let maxDim = CGFloat(Self.maxTextureDimension)
        var working = source
        if originalExtent.width > maxDim || originalExtent.height > maxDim {
            let scale = min(maxDim / originalExtent.width, maxDim / originalExtent.height)
            metalPipelineLog.info("renderOffscreen: downscaling \(Int(originalExtent.width))x\(Int(originalExtent.height)) by \(scale, format: .fixed(precision: 4)) to fit max texture dim \(Int(maxDim))")
            working = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        let extent = working.extent
        let width = Int(extent.width)
        let height = Int(extent.height)
        guard width > 0, height > 0 else { return nil }
        let outputCrop: CameraRawCrop?
        if cropToOutput {
            guard let sensorCrop = settings.crop, sensorCrop.isEffectiveCrop else { return nil }
            outputCrop = sensorCrop.transformedForDisplay(orientation: exifOrientation)
        } else {
            outputCrop = nil
        }
        let outputWidth: Int
        let outputHeight: Int
        if let crop = outputCrop {
            let left = min(crop.left ?? 0, crop.right ?? 1)
            let right = max(crop.left ?? 0, crop.right ?? 1)
            let top = min(crop.top ?? 0, crop.bottom ?? 1)
            let bottom = max(crop.top ?? 0, crop.bottom ?? 1)
            outputWidth = max(1, Int((Double(width) * max(right - left, 0.0001)).rounded()))
            outputHeight = max(1, Int((Double(height) * max(bottom - top, 0.0001)).rounded()))
        } else if let outputSize,
                  outputSize.width.isFinite, outputSize.height.isFinite,
                  outputSize.width > 0, outputSize.height > 0 {
            outputWidth = max(1, Int(min(outputSize.width.rounded(), CGFloat(Self.maxTextureDimension))))
            outputHeight = max(1, Int(min(outputSize.height.rounded(), CGFloat(Self.maxTextureDimension))))
        } else {
            outputWidth = width
            outputHeight = height
        }

        // Serialized by `offscreenRenderQueue` (this function only runs there), so the shared
        // pipeline's mutable state (LUT, params, WB cache) is never touched concurrently.
        return autoreleasepool {
        let needsMipmaps = (settings.clarity2012 ?? 0) != 0
            || (settings.filmEmulation?.hasSpatialEffects ?? false)
            || settings.hasActiveRedaction

        // 1. Upload source CIImage to Metal texture (skipping mipmap allocation/generation
        //    unless Clarity, spatial film effects, or Anonymizer/Redact need them).
        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: needsMipmaps
        )
        srcDesc.usage = [.shaderRead, .shaderWrite]
        srcDesc.storageMode = .private
        guard let srcTexture = renderDevice.makeTexture(descriptor: srcDesc),
              let uploadCmdBuf = renderQueue.makeCommandBuffer() else { return nil }

        let dest = CIRenderDestination(
            width: width, height: height, pixelFormat: .rgba16Float,
            commandBuffer: uploadCmdBuf, mtlTextureProvider: { srcTexture }
        )
        dest.isFlipped = true
        dest.colorSpace = Self.colorSpace

        let translated = working.transformed(by: CGAffineTransform(
            translationX: -extent.origin.x, y: -extent.origin.y
        ))
        do {
            try pipeline.ciContext.startTask(
                toRender: translated,
                from: CGRect(x: 0, y: 0, width: width, height: height),
                to: dest, at: .zero
            )
        } catch {
            metalPipelineLog.error("renderOffscreen: CIImage upload failed: \(error)")
            return nil
        }
        if needsMipmaps, let blit = uploadCmdBuf.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: srcTexture)
            blit.endEncoding()
        }
        // Commit without an intermediate CPU stall: downstream mask/compute work runs on the
        // same serial `renderQueue`, and we wait once on `computeCmdBuf` below.
        uploadCmdBuf.commit()

        // 2. Propagate as-shot WB reference (and reset to neutral defaults when absent so
        //    this reused offscreen singleton never leaks a previous RAW's WB onto later photos).
        pipeline.asShotTemperature = settings.asShotNeutralTemperature ?? 6500.0
        pipeline.asShotTint = settings.asShotNeutralTint ?? 0.0

        // 3. Generate LUT and set parameters. This engine outlives the render: a cropped
        // render leaves its crop viewport (center, straighten rotation, crop extent) behind, and
        // `updateParams` copies the stored viewport into the params. Start every render from the
        // identity viewport so an uncropped photo after a straightened one in a batch isn't
        // rendered rotated and masked to the previous crop; the cropped path sets its own below.
        pipeline.replaceViewportState(with: ViewportStateSnapshot())
        pipeline.cachedWatermarkFrame = outputCrop == nil ? 0 : 1
        pipeline.cachedWatermarkImageSize = MTLSize(width: outputWidth, height: outputHeight, depth: 1)
        pipeline.updateParams(settings)

        // The offscreen pipeline has no persistent source texture, so `updateParams` can't size
        // raster alpha — rebuild it explicitly at the working resolution using the exact same
        // slice planner as `updateParams` (including linked masks and AI+Brush layers).
        let allExportMasks = settings.localAdjustments ?? []
        let enabledExportMasks = Array(allExportMasks.filter { $0.enabled }.prefix(Self.maxMasks))
        let (alphaSourcesForExport, _) = Self.collectMaskAlphaSources(
            for: enabledExportMasks,
            allMasks: allExportMasks
        )
        pipeline.rebuildMaskAlpha(
            alphaSourcesForExport,
            size: MTLSize(width: width, height: height, depth: 1),
            waitForCompletion: false
        )

        // Same reasoning for watermark layers: `updateParams` (just above) had no persistent
        // source texture to size against, so it only assigned order-buffer slots. Refresh the
        // actual texture + geometry data now, at the export's real working resolution, before
        // the dispatch below reads it.
        let watermarkLayersForExport = (settings.watermarkLayers ?? [])
            .filter(\.enabled)
            .prefix(Self.maxWatermarks)
        pipeline.refreshWatermarkParams(
            Array(watermarkLayersForExport),
            imageSize: MTLSize(width: outputWidth, height: outputHeight, depth: 1)
        )

        // 3. Create output texture (managed — CIImage can create from it)
        let outDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: outputWidth, height: outputHeight, mipmapped: false
        )
        outDesc.usage = [.shaderRead, .shaderWrite]
        outDesc.storageMode = .shared
        guard let outTexture = renderDevice.makeTexture(descriptor: outDesc) else { return nil }

        // 4. Dispatch the same compiled render graph used by the live preview.
        guard let paramsBuffer = pipeline.paramsBufferHandle.resource,
              let computeCmdBuf = renderQueue.makeCommandBuffer() else { return nil }

        let ptr = paramsBuffer.contents().bindMemory(to: EditParams.self, capacity: 1)
        ptr.pointee.scale = SIMD2<Float>(
            Float(outputWidth) / Float(width),
            Float(outputHeight) / Float(height)
        )
        ptr.pointee.sourceSize = SIMD2<Float>(Float(width), Float(height))
        ptr.pointee.drawableSize = SIMD2<Float>(Float(outputWidth), Float(outputHeight))
        if let crop = outputCrop {
            let left = min(crop.left ?? 0, crop.right ?? 1)
            let right = max(crop.left ?? 0, crop.right ?? 1)
            let top = min(crop.top ?? 0, crop.bottom ?? 1)
            let bottom = max(crop.top ?? 0, crop.bottom ?? 1)
            pipeline.updateCropViewport(
                containerSize: CGSize(width: outputWidth, height: outputHeight),
                imageSize: CGSize(width: width, height: height),
                cropLeft: left,
                cropTop: top,
                cropRight: right,
                cropBottom: bottom,
                angleDegrees: crop.angle ?? 0
            )
            // Exact-size offscreen crop outputs must fill every edge pixel without
            // aspect-fit letterbox rounding clipping the outermost row or column.
            ptr.pointee.viewportOrigin = SIMD2<Float>(Float(left), Float(top))
            ptr.pointee.viewportSize = SIMD2<Float>(
                Float(max(right - left, 0.0001)),
                Float(max(bottom - top, 0.0001))
            )
            ptr.pointee.viewportCenter = SIMD2<Float>(
                Float((left + right) / 2),
                Float((top + bottom) / 2)
            )
            ptr.pointee.cropHalfExtent = SIMD2<Float>(0.5, 0.5)
            ptr.pointee.sourceSize = SIMD2<Float>(Float(width), Float(height))
            ptr.pointee.drawableSize = SIMD2<Float>(Float(outputWidth), Float(outputHeight))
        } else {
            ptr.pointee.viewportOrigin = .zero
            ptr.pointee.viewportSize = SIMD2<Float>(1.0, 1.0)
            ptr.pointee.watermarkFrame = 0
        }

        guard pipeline.encodeRenderGraph(
            source: srcTexture,
            destination: outTexture,
            baseParams: ptr.pointee,
            workingInOutputFrame: outputCrop != nil,
            commandBuffer: computeCmdBuf
        ) else { return nil }
        computeCmdBuf.commit()
        computeCmdBuf.waitUntilCompleted()
        guard uploadCmdBuf.status == .completed, computeCmdBuf.status == .completed else {
            metalPipelineLog.error("renderOffscreen: GPU command buffer failed (upload: \(uploadCmdBuf.status.rawValue), compute: \(computeCmdBuf.status.rawValue))")
            return nil
        }

        // 5. Create CIImage from output texture
        // CIImage(mtlTexture:) produces a vertically flipped image — correct with orientation
        guard let result = CIImage(mtlTexture: outTexture, options: [
            .colorSpace: Self.colorSpace
        ]) else { return nil }
        return result.oriented(.downMirrored)
        }
    }

    /// Returns true if settings have no visual adjustments (all filters would be identity).
    nonisolated static func isIdentitySettings(_ settings: CameraRawSettings) -> Bool {
        let noTonal = ToneCurveGenerator.isIdentity(settings: settings)
        let noOutputToneMap = settings.sourceHasHDRHeadroom != true || settings.hdrEditMode == 1
        let noVibrance = settings.vibrance == nil || settings.vibrance == 0
        let noSaturation = settings.saturation == nil || settings.saturation == 0
        let noDensity = settings.globalDensity == nil || settings.globalDensity == 0
        let noSharpness = settings.sharpness == nil || settings.sharpness == 0
        let noClarity = settings.clarity2012 == nil || settings.clarity2012 == 0
        let noDehaze = settings.dehaze == nil || settings.dehaze == 0
        let noHighlightReconstruction = (settings.highlightReconstruction ?? 0) <= 0
        let noWB = settings.whiteBalance == "As Shot"
            || (settings.temperature == nil && settings.incrementalTemperature == nil
                && settings.tint == nil && settings.incrementalTint == nil)
        let noMasks = !(settings.localAdjustments?.contains(where: \.enabled) ?? false)
        let noWatermarks = !(settings.watermarkLayers?.contains(where: \.enabled) ?? false)
        let noHSL = settings.hslAdjustments?.isEmpty ?? true
        let noAnonymizer = settings.anonymizer?.isEmpty ?? true
        let noFilmEmulation = settings.filmEmulation?.isEmpty ?? true
        return noTonal && noOutputToneMap && noVibrance && noSaturation && noDensity
            && noSharpness && noClarity && noDehaze && noHighlightReconstruction && noWB && noMasks
            && noWatermarks && noHSL && noAnonymizer && noFilmEmulation
    }
}

/// Main-actor ownership boundary for interactive Develop and Clean Feed rendering.
///
/// `MetalEditPipeline` remains the reusable render engine because its offscreen instance belongs
/// to a dedicated serial queue. Live instances, however, can only be constructed through this
/// facade: the engine's live initializer is file-private, and every render-state operation exposed
/// here is main-actor isolated by the type. The operations documented as worker-safe by the engine
/// (source upload, adjacent-source precache, context warmup, and white-balance solving) are
/// deliberately nonisolated so decode and sampling work do not move back onto the UI executor.
@MainActor
final class MetalLivePreviewPipeline {
    /// The immutable engine reference is safe to read from the explicitly nonisolated forwarding
    /// methods because `MetalEditPipeline` is Sendable and those entry points use lock-backed or
    /// call-local state. Mutable render state remains inaccessible outside the main actor.
    nonisolated private let engine: MetalEditPipeline
    private weak var mirrorFacade: MetalLivePreviewPipeline?

    init?(
        device: MTLDevice,
        commandQueue: MTLCommandQueue,
        imageMemoryCoordinator: ImageMemoryCoordinator = .shared,
        enablesSpeculativePrecache: Bool = true
    ) {
        guard let engine = MetalEditPipeline(
            device: device,
            commandQueue: commandQueue,
            imageMemoryCoordinator: imageMemoryCoordinator,
            enablesSpeculativePrecache: enablesSpeculativePrecache
        ) else { return nil }
        self.engine = engine
    }

    var sourceTexture: MTLTexture? { engine.sourceTexture }
    var sourceTextureSize: CGSize? { engine.sourceTextureSize }
    var hasSourceTexture: Bool { engine.hasSourceTexture }
    var paramsBuffer: MTLBuffer? { engine.paramsBuffer }
    var lutTexture: MTLTexture { engine.lutTexture }
    var colorLUTTexture: MTLTexture { engine.colorLUTTexture }
    var maskBuffer: MTLBuffer? { engine.maskBuffer }
    var hslBuffer: MTLBuffer? { engine.hslBuffer }
    var orderBuffer: MTLBuffer? { engine.orderBuffer }
    var hasOverlayPipeline: Bool { engine.hasOverlayPipeline }
    var hasBrushPipeline: Bool { engine.hasBrushPipeline }
    var brushAlphaTexture: MTLTexture? { engine.brushAlphaTexture }

    var gamutClipMode: UInt32 {
        get { engine.gamutClipMode }
        set { engine.gamutClipMode = newValue }
    }

    var maskOverlayMaskID: UUID? {
        get { engine.maskOverlayMaskID }
        set { engine.maskOverlayMaskID = newValue }
    }

    var maskMattePreviewMaskID: UUID? {
        get { engine.maskMattePreviewMaskID }
        set { engine.maskMattePreviewMaskID = newValue }
    }

    var maskOverlayModeOverride: UInt32 {
        get { engine.maskOverlayModeOverride }
        set { engine.maskOverlayModeOverride = newValue }
    }

    var asShotTemperature: Double {
        get { engine.asShotTemperature }
        set { engine.asShotTemperature = newValue }
    }

    var asShotTint: Double {
        get { engine.asShotTint }
        set { engine.asShotTint = newValue }
    }

    var mirror: MetalLivePreviewPipeline? {
        get { mirrorFacade }
        set {
            mirrorFacade = newValue
            engine.mirror = newValue?.engine
        }
    }

    var onParamsChanged: (() -> Void)? {
        get { engine.onParamsChanged }
        set { engine.onParamsChanged = newValue }
    }

    func updateParams(_ settings: CameraRawSettings?) { engine.updateParams(settings) }
    /// See `MetalEditPipeline.holdMirrorParams(_:)`.
    func holdMirrorParams(_ settings: CameraRawSettings?) { engine.holdMirrorParams(settings) }
    func releaseMirrorParams() { engine.releaseMirrorParams() }
    var isHoldingMirrorParams: Bool { engine.isHoldingMirrorParams }
    func updateOverlayParams(geometry: EllipseMaskGeometry?, visible: Bool) {
        engine.updateOverlayParams(geometry: geometry, visible: visible)
    }
    func rebuildMaskAlpha(_ sources: [MaskAlphaSource], size: MTLSize) -> MTLTexture? {
        engine.rebuildMaskAlpha(sources, size: size)
    }
    func rebuildBrushAlpha(_ masks: [BrushMaskGeometry], size: MTLSize) -> MTLTexture? {
        engine.rebuildBrushAlpha(masks, size: size)
    }
    @discardableResult
    func beginLiveBrushStroke(layer: Int) -> Bool {
        engine.beginLiveBrushStroke(layer: layer)
    }
    func endLiveBrushStroke() {
        engine.endLiveBrushStroke()
    }
    @discardableResult
    func stampBrushStroke(_ stroke: BrushStroke, layer: Int) -> Bool {
        engine.stampBrushStroke(stroke, layer: layer)
    }
    func waitForCommittedGPUWork() { engine.waitForCommittedGPUWork() }
    func clearBrushAlpha() { engine.clearBrushAlpha() }
    func refreshMaskAlpha(_ sources: [MaskAlphaSource], size: MTLSize) {
        engine.refreshMaskAlpha(sources, size: size)
    }
    func refreshBrushAlpha(_ masks: [BrushMaskGeometry], size: MTLSize) {
        engine.refreshBrushAlpha(masks, size: size)
    }
    func refreshWatermarkParams(_ layers: [WatermarkLayer], imageSize: MTLSize) -> [UUID: Int] {
        engine.refreshWatermarkParams(layers, imageSize: imageSize)
    }
    func render(
        to drawable: CAMetalDrawable,
        drawableSize: CGSize,
        useNearestNeighbor: Bool = false
    ) -> Bool {
        engine.render(
            to: drawable,
            drawableSize: drawableSize,
            useNearestNeighbor: useNearestNeighbor
        )
    }
    func clearSourceTexture() { engine.clearSourceTexture() }
    func beginSourceImageSession(_ sessionGeneration: UInt64) {
        engine.beginSourceImageSession(sessionGeneration)
    }
    func beginSourceImagePublication(_ sessionGeneration: UInt64) {
        engine.beginSourceImagePublication(sessionGeneration)
    }
    func shareSourceTexture(with other: MetalLivePreviewPipeline) {
        engine.shareSourceTexture(with: other.engine)
    }
    func updateViewport(
        zoomScale: CGFloat,
        offset: CGSize,
        containerSize: CGSize,
        imageSize: CGSize
    ) {
        engine.updateViewport(
            zoomScale: zoomScale,
            offset: offset,
            containerSize: containerSize,
            imageSize: imageSize
        )
    }
    func updateCropViewport(
        containerSize: CGSize,
        imageSize: CGSize,
        cropLeft: Double,
        cropTop: Double,
        cropRight: Double,
        cropBottom: Double,
        angleDegrees: Double,
        zoomScale: CGFloat = 1.0,
        offset: CGSize = .zero,
        handlePadding: CGFloat = 0
    ) {
        engine.updateCropViewport(
            containerSize: containerSize,
            imageSize: imageSize,
            cropLeft: cropLeft,
            cropTop: cropTop,
            cropRight: cropRight,
            cropBottom: cropBottom,
            angleDegrees: angleDegrees,
            zoomScale: zoomScale,
            offset: offset,
            handlePadding: handlePadding
        )
    }
    func applyCachedTexture(
        for url: URL,
        exifOrientation: Int = 1,
        decodeMaxPixelSize: CGFloat? = nil,
        rawDecodeProfile: RAWDecodeProfile? = nil
    ) -> (neutralTemperature: Float, neutralTint: Float)? {
        engine.applyCachedTexture(
            for: url,
            exifOrientation: exifOrientation,
            decodeMaxPixelSize: decodeMaxPixelSize,
            rawDecodeProfile: rawDecodeProfile
        )
    }
    func parkCurrentSourceInSpeculativeCache(
        for url: URL,
        neutralTemperature: Float,
        neutralTint: Float,
        exifOrientation: Int,
        decodeMaxPixelSize: CGFloat,
        rawDecodeProfile: RAWDecodeProfile? = nil
    ) {
        engine.parkCurrentSourceInSpeculativeCache(
            for: url,
            neutralTemperature: neutralTemperature,
            neutralTint: neutralTint,
            exifOrientation: exifOrientation,
            decodeMaxPixelSize: decodeMaxPixelSize,
            rawDecodeProfile: rawDecodeProfile
        )
    }
    nonisolated func hasCachedTexture(
        for url: URL,
        exifOrientation: Int = 1,
        decodeMaxPixelSize: CGFloat? = nil,
        rawDecodeProfile: RAWDecodeProfile? = nil
    ) -> Bool {
        engine.hasCachedTexture(
            for: url,
            exifOrientation: exifOrientation,
            decodeMaxPixelSize: decodeMaxPixelSize,
            rawDecodeProfile: rawDecodeProfile
        )
    }
    func sourceTextureHandle() -> MTLTextureWrapper? { engine.sourceTextureHandle() }
    nonisolated func readBackSourceTexture(_ handle: MTLTextureWrapper, maxPixelSize: CGFloat) -> CGImage? {
        engine.readBackSourceTexture(handle, maxPixelSize: maxPixelSize)
    }
    var renderGraphIntermediateAllocationCount: Int { engine.renderGraphIntermediateAllocationCount }
    var aiMaskTextureDecodeCount: Int { engine.aiMaskTextureDecodeCount }
    var cachedAIMaskTextureCount: Int { engine.cachedAIMaskTextureCount }
    nonisolated var sourceTextureRevision: UInt64 { engine.sourceTextureRevision }
    func renderLiveFrameForTesting(into texture: MTLTexture) -> Bool {
        engine.renderLiveFrameForTesting(into: texture)
    }

    func renderLiveSnapshotCGImage(
        crop: CameraRawCrop?,
        exifOrientation: Int,
        maxLongEdge: Int,
        isHDR: Bool
    ) -> CGImage? {
        engine.renderLiveSnapshotCGImage(
            crop: crop,
            exifOrientation: exifOrientation,
            maxLongEdge: maxLongEdge,
            isHDR: isHDR
        )
    }

    func renderLiveSnapshotCGImageAsync(
        crop: CameraRawCrop?,
        exifOrientation: Int,
        maxLongEdge: Int,
        isHDR: Bool
    ) async -> CGImage? {
        await engine.renderLiveSnapshotCGImageAsync(
            crop: crop,
            exifOrientation: exifOrientation,
            maxLongEdge: maxLongEdge,
            isHDR: isHDR
        )
    }

    nonisolated func uploadSourceImage(_ image: CIImage, exifOrientation: Int = 1) {
        engine.uploadSourceImage(image, exifOrientation: exifOrientation)
    }
    @discardableResult
    nonisolated func uploadSourceImage(
        _ image: CIImage,
        exifOrientation: Int = 1,
        sessionGeneration: UInt64
    ) -> Bool {
        engine.uploadSourceImage(
            image,
            exifOrientation: exifOrientation,
            sessionGeneration: sessionGeneration
        )
    }
    nonisolated func precacheTexture(
        for url: URL,
        ciImage: CIImage,
        neutralTemperature: Float = 6500,
        neutralTint: Float = 0,
        exifOrientation: Int = 1,
        decodeMaxPixelSize: CGFloat? = nil,
        rawDecodeProfile: RAWDecodeProfile? = nil,
        permit: UInt64? = nil
    ) {
        engine.precacheTexture(
            for: url,
            ciImage: ciImage,
            neutralTemperature: neutralTemperature,
            neutralTint: neutralTint,
            exifOrientation: exifOrientation,
            decodeMaxPixelSize: decodeMaxPixelSize,
            rawDecodeProfile: rawDecodeProfile,
            permit: permit
        )
    }
    nonisolated func beginSpeculativePrecache() -> UInt64? { engine.beginSpeculativePrecache() }
    nonisolated func discardSpeculativeTextures() { engine.discardSpeculativeTextures() }
    nonisolated func discardSpeculativeTexture(for url: URL) { engine.discardSpeculativeTexture(for: url) }
    nonisolated func warmupCIContext() { engine.warmupCIContext() }
    nonisolated func solveWhiteBalance(
        forNeutralLinearRGB rgb: SIMD3<Float>
    ) -> (temperature: Double, tint: Double)? {
        engine.solveWhiteBalance(forNeutralLinearRGB: rgb)
    }
}

/// Latest load outcome per watermark library asset, across every render engine. The texture
/// loader skips an asset whose PNG cannot be read or decoded (the layer renders as a no-op);
/// export checks this after rendering so such a file is reported instead of silently shipping
/// without its watermark.
/// Decoded watermark PNGs keyed by asset and library revision, shared by every render engine.
/// The live (main-thread) engine only reads from it and asks for misses to be loaded here in the
/// background; the offscreen engine fills it with its own synchronous (off-main) reads.
nonisolated final class WatermarkDecodedImageCache: Sendable {
    static let shared = WatermarkDecodedImageCache()

    private struct Key: Hashable {
        let id: UUID
        let revision: Int
    }

    private struct State {
        var images: [Key: CGImage] = [:]
        var inFlight: Set<Key> = []
        var failedUntil: [Key: ContinuousClock.Instant] = [:]
        var generation = 0
    }

    private let state = Mutex(State())

    /// Bumped whenever a background load stores an image, so memoized partial builds retry.
    var generation: Int { state.withLock { $0.generation } }

    func image(for id: UUID, revision: Int) -> CGImage? {
        state.withLock { $0.images[Key(id: id, revision: revision)] }
    }

    func store(_ image: CGImage, for id: UUID, revision: Int) {
        state.withLock { state in
            // Older revisions can never be asked for again (the revision only grows).
            state.images = state.images.filter { $0.key.revision >= revision }
            state.images[Key(id: id, revision: revision)] = image
        }
    }

    /// A background load of this asset failed within the last couple of seconds.
    func recentlyFailed(_ id: UUID, revision: Int) -> Bool {
        state.withLock { state in
            guard let until = state.failedUntil[Key(id: id, revision: revision)] else { return false }
            return ContinuousClock.now < until
        }
    }

    func removeAll() {
        state.withLock { state in
            state.images.removeAll()
            state.failedUntil.removeAll()
        }
    }

    /// Reads and decodes `ids` off the main thread (skipping cached or in-flight ones) and posts
    /// `.watermarkDecodedImagesDidLoad` on the main thread when at least one arrived.
    func loadInBackground(_ ids: [UUID], revision: Int) {
        let keys: [Key] = state.withLock { state in
            let now = ContinuousClock.now
            let wanted = ids.map { Key(id: $0, revision: revision) }.filter { key in
                state.images[key] == nil && !state.inFlight.contains(key)
                    && !(state.failedUntil[key].map { now < $0 } ?? false)
            }
            state.inFlight.formUnion(wanted)
            return wanted
        }
        guard !keys.isEmpty else { return }
        Task.detached(priority: .userInitiated) { [self] in
            var loadedAny = false
            for key in keys {
                let image = MetalEditPipeline.readWatermarkImage(assetID: key.id)
                state.withLock { state in
                    state.inFlight.remove(key)
                    if let image {
                        state.images = state.images.filter { $0.key.revision >= key.revision }
                        state.images[key] = image
                        state.failedUntil.removeValue(forKey: key)
                        state.generation &+= 1
                    } else {
                        state.failedUntil[key] = .now + .seconds(2)
                    }
                }
                if image != nil { loadedAny = true }
            }
            guard loadedAny else { return }
            await MainActor.run {
                NotificationCenter.default.post(name: .watermarkDecodedImagesDidLoad, object: nil)
            }
        }
    }
}

extension Notification.Name {
    /// A watermark PNG the live preview asked for finished loading in the background.
    static let watermarkDecodedImagesDidLoad = Notification.Name("watermarkDecodedImagesDidLoad")
}

nonisolated enum WatermarkTextureLoadFailures {
    private static let failed = Mutex<Set<UUID>>([])

    static func record(failed failedIDs: [UUID], loaded loadedIDs: [UUID]) {
        guard !failedIDs.isEmpty || !loadedIDs.isEmpty else { return }
        failed.withLock { failed in
            failed.subtract(loadedIDs)
            failed.formUnion(failedIDs)
        }
    }

    /// Whether the most recent load attempt for `assetID` failed.
    static func lastLoadFailed(_ assetID: UUID) -> Bool {
        failed.withLock { $0.contains(assetID) }
    }
}
