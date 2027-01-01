import Accelerate
import CoreGraphics
import CoreML
import Foundation
import Vision

/// Runs the downloaded MobileCLIP-S2 image and text encoders. Both map into the same 512-D space,
/// so the cosine similarity of an image and a text embedding measures how well the text describes
/// the image. Embeddings are returned L2-normalized, making that similarity a plain dot product.
nonisolated final class ContentSearchEncoder: @unchecked Sendable {
    static let shared = ContentSearchEncoder()
    static let dimension = 512
    static let imageSide = 256

    enum EncoderError: LocalizedError {
        case modelNotInstalled
        case invalidOutput

        var errorDescription: String? {
            switch self {
            case .modelNotInstalled:
                return String(localized: "The content search model isn't downloaded. Download it in Settings > General > Content Search.")
            case .invalidOutput:
                return String(localized: "The content search model returned an unexpected result.")
            }
        }
    }

    private let lock = NSLock()
    private var imageModel: MLModel?
    private var textModel: MLModel?
    private var tokenizer: CLIPTokenizer?
    private var pressureRegistration: ImageMemoryCoordinator.Registration?
    private let locations: ContentSearchModelStore.Locations

    init(locations: ContentSearchModelStore.Locations = .standard, memoryCoordinator: ImageMemoryCoordinator = .shared) {
        self.locations = locations
        pressureRegistration = memoryCoordinator.registerPressureEviction(level: .critical) { [weak self] in
            self?.unloadModels()
        }
    }

    func unloadModels() {
        lock.withLock {
            imageModel = nil
            textModel = nil
            tokenizer = nil
        }
    }

    /// Normalized embedding of `image`, centre-cropped to a square like the model's training data.
    func embedding(for image: CGImage) throws -> [Float] {
        let model = try lock.withLock { try loadedImageModel() }
        guard let constraint = model.modelDescription.inputDescriptionsByName["image"]?.imageConstraint else {
            throw EncoderError.invalidOutput
        }
        let value = try MLFeatureValue(
            cgImage: image,
            constraint: constraint,
            options: [.cropAndScale: VNImageCropAndScaleOption.centerCrop.rawValue]
        )
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": value]))
        return try Self.normalizedEmbedding(from: output)
    }

    /// Normalized embedding of an English `text` query.
    func embedding(for text: String) throws -> [Float] {
        let (model, tokenizer) = try lock.withLock { (try loadedTextModel(), try loadedTokenizer()) }
        let ids = tokenizer.encodeFull(text)
        let array = try MLMultiArray(shape: [1, NSNumber(value: CLIPTokenizer.contextLength)], dataType: .int32)
        let pointer = array.dataPointer.bindMemory(to: Int32.self, capacity: ids.count)
        for (index, id) in ids.enumerated() { pointer[index] = id }
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "text": MLFeatureValue(multiArray: array),
        ]))
        return try Self.normalizedEmbedding(from: output)
    }

    static func normalizedEmbedding(from output: MLFeatureProvider) throws -> [Float] {
        guard let array = output.featureValue(for: "final_emb_1")?.multiArrayValue,
              array.count == dimension else { throw EncoderError.invalidOutput }
        var vector = MLShapedArray<Float>(converting: array).scalars
        return try normalized(&vector)
    }

    static func normalized(_ vector: inout [Float]) throws -> [Float] {
        var norm: Float = 0
        vDSP_svesq(vector, 1, &norm, vDSP_Length(vector.count))
        norm = norm.squareRoot()
        guard norm.isFinite, norm > 0 else { throw EncoderError.invalidOutput }
        var scale = 1 / norm
        vDSP_vsmul(vector, 1, &scale, &vector, 1, vDSP_Length(vector.count))
        return vector
    }

    // MARK: - Loading (caller holds `lock`)

    private func configuration() -> MLModelConfiguration {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        return configuration
    }

    private func loadedImageModel() throws -> MLModel {
        if let imageModel { return imageModel }
        guard locations.isInstalled else { throw EncoderError.modelNotInstalled }
        let model = try MLModel(contentsOf: locations.compiledModelURL(.image), configuration: configuration())
        imageModel = model
        return model
    }

    private func loadedTextModel() throws -> MLModel {
        if let textModel { return textModel }
        guard locations.isInstalled else { throw EncoderError.modelNotInstalled }
        let model = try MLModel(contentsOf: locations.compiledModelURL(.text), configuration: configuration())
        textModel = model
        return model
    }

    private func loadedTokenizer() throws -> CLIPTokenizer {
        if let tokenizer { return tokenizer }
        guard locations.isInstalled else { throw EncoderError.modelNotInstalled }
        let loaded = try CLIPTokenizer(mergesURL: locations.mergesURL)
        tokenizer = loaded
        return loaded
    }
}
