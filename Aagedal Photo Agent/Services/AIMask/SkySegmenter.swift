import CoreImage
import CoreML
import Foundation

/// Runs the downloaded SkySeg U²-Net Core ML model (`melmass/skyseg-coreml`, MIT) on the Neural
/// Engine (~17 ms on Apple Silicon) to produce a 320×320 sky probability map, ready to be
/// upsampled and snapped cleanly around branches and rooflines by `AIMaskGuidedFilter`.
nonisolated final class SkySegmenter: @unchecked Sendable {
    static let shared = SkySegmenter()
    static let inputSide = 320
    /// Photos whose peak sky probability stays below this threshold contain no sky.
    static let minimumPeakProbability: Float = 0.35

    private let lock = NSLock()
    private var model: MLModel?
    private weak var cachedImage: CIImage?
    private var cachedProbability: [Float]?
    private var pressureRegistration: ImageMemoryCoordinator.Registration?

    private init(memoryCoordinator: ImageMemoryCoordinator = .shared) {
        pressureRegistration = memoryCoordinator.registerPressureEviction(level: .critical) { [weak self] in
            self?.unloadModel()
        }
    }

    func unloadModel() {
        lock.withLock {
            model = nil
            cachedImage = nil
            cachedProbability = nil
        }
    }

    func evictCacheIfImageDeallocated() {
        lock.withLock {
            if cachedImage == nil {
                cachedProbability = nil
            }
        }
    }

    /// Returns a `320×320` top-to-bottom `[0, 1]` sky probability map, or throws `.noSkyFound`
    /// when the photograph contains no sky.
    func predictSkyProbability(for image: CIImage) throws -> [Float] {
        try lock.withLock {
            if let cachedProbability, cachedImage === image {
                return cachedProbability
            }
            let model = try loadedModel()
            let inputTensor = try AIMaskImageTensor.renderImageNetNormalizedNCHW(
                from: image,
                side: Self.inputSide
            )
            let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                "image": MLFeatureValue(multiArray: inputTensor),
            ]))
            guard let scoreArray = output.featureValue(for: "score")?.multiArrayValue else {
                throw AIMaskGeneratorError.couldNotGenerateMask
            }
            let scalars = MLShapedArray<Float>(converting: scoreArray).scalars
            let normalized = try Self.normalizeScoreMap(scalars, side: Self.inputSide)
            cachedImage = image
            cachedProbability = normalized
            return normalized
        }
    }

    /// Normalizes SkySeg's `[0, 1]` score map without amplifying noise on sky-free scenes.
    static func normalizeScoreMap(_ raw: [Float], side: Int) throws -> [Float] {
        let count = side * side
        guard raw.count >= count else { throw AIMaskGeneratorError.couldNotGenerateMask }
        var minValue: Float = .infinity
        var maxValue: Float = -.infinity
        for i in 0..<count {
            let v = raw[i]
            guard v.isFinite else { continue }
            if v < minValue { minValue = v }
            if v > maxValue { maxValue = v }
        }
        guard maxValue.isFinite, minValue.isFinite, maxValue >= minimumPeakProbability else {
            throw AIMaskGeneratorError.noSkyFound
        }
        let floor = min(minValue, 0.05)
        let span = max(maxValue - floor, 1e-4)
        var result = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let v = raw[i]
            guard v.isFinite else {
                result[i] = 0
                continue
            }
            let scaled = (v - floor) / span
            result[i] = scaled.isFinite ? min(max(scaled, 0), 1) : 0
        }
        return result
    }

    private func loadedModel() throws -> MLModel {
        if let model { return model }
        guard AIMaskModelStore.isInstalled(.sky),
              let url = AIMaskModelStore.compiledModelURL(for: .sky) else {
            throw AIMaskGeneratorError.skyModelUnavailable
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        let loaded = try MLModel(contentsOf: url, configuration: configuration)
        model = loaded
        return loaded
    }
}
