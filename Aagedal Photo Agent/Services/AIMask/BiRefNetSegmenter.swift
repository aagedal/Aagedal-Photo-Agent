import CoreImage
import CoreML
import Foundation

/// Runs the downloaded BiRefNet Lite 1024 Core ML model (`Thuul/birefnet-lite-coreml`, MIT) on
/// the Apple Neural Engine to produce a crisp 1024×1024 soft subject alpha matte. The matte is
/// weakly cached per `CIImage`, so generating Subject and Background on the same photo runs the
/// network only once.
nonisolated final class BiRefNetSegmenter: @unchecked Sendable {
    static let shared = BiRefNetSegmenter()
    static let inputSide = 1024

    private let lock = NSLock()
    private var model: MLModel?
    private weak var cachedImage: CIImage?
    private var cachedAlpha: [Float]?
    private let context = CIContext(options: [.cacheIntermediates: false])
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
            cachedAlpha = nil
        }
    }

    /// Returns a `1024×1024` top-to-bottom `[0, 1]` subject alpha matte for `image`.
    func predictSubjectAlpha(for image: CIImage) throws -> [Float] {
        try lock.withLock {
            if let cachedAlpha, cachedImage === image {
                return cachedAlpha
            }
            let model = try loadedModel()
            let inputTensor = try AIMaskImageTensor.renderImageNetNormalizedNCHW(
                from: image,
                side: Self.inputSide,
                context: context
            )
            let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                "image": MLFeatureValue(multiArray: inputTensor),
            ]))
            guard let logits = output.featureValue(for: "logits")?.multiArrayValue else {
                throw AIMaskGeneratorError.couldNotGenerateMask
            }
            let alpha = Self.sigmoidAlpha(from: logits, side: Self.inputSide)
            guard alpha.count == Self.inputSide * Self.inputSide else {
                throw AIMaskGeneratorError.couldNotGenerateMask
            }
            cachedImage = image
            cachedAlpha = alpha
            return alpha
        }
    }

    static func sigmoidAlpha(from logits: MLMultiArray, side: Int) -> [Float] {
        let count = side * side
        let scalars = MLShapedArray<Float>(converting: logits).scalars
        guard scalars.count >= count else { return [] }
        var alpha = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let x = scalars[i]
            if x >= 0 {
                let z = expf(-x)
                alpha[i] = 1.0 / (1.0 + z)
            } else {
                let z = expf(x)
                alpha[i] = z / (1.0 + z)
            }
        }
        return alpha
    }

    private func loadedModel() throws -> MLModel {
        if let model { return model }
        guard AIMaskModelStore.isInstalled(.subject),
              let url = AIMaskModelStore.compiledModelURL(for: .subject) else {
            throw AIMaskGeneratorError.subjectModelUnavailable
        }
        let configuration = MLModelConfiguration()
        // BiRefNet Lite's Core ML conversion is built specifically for the Apple Neural Engine.
        configuration.computeUnits = .cpuAndNeuralEngine
        let loaded = try MLModel(contentsOf: url, configuration: configuration)
        model = loaded
        return loaded
    }
}
