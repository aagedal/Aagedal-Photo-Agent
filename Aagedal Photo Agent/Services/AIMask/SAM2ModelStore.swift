import CoreML
import Foundation
import Observation

/// Apple's Core ML conversion of SAM 2.1 Large (Apache-2.0, `apple/coreml-sam2.1-large`), fetched
/// on demand for interactive object masking. Every file is pinned to an immutable revision,
/// byte count and SHA-256 and downloaded through `WhisperModelDownloadService`'s verified transfer.
/// The three `.mlpackage`s are then reassembled from those flat files and compiled locally; only
/// the compiled `.mlmodelc`s are kept.
nonisolated enum SAM2ModelStore {
    enum Component: String, CaseIterable, Sendable {
        case imageEncoder
        case promptEncoder
        case maskDecoder

        var packageName: String {
            switch self {
            case .imageEncoder: return "SAM2_1LargeImageEncoderFLOAT16"
            case .promptEncoder: return "SAM2_1LargePromptEncoderFLOAT16"
            case .maskDecoder: return "SAM2_1LargeMaskDecoderFLOAT16"
            }
        }

        fileprivate var idStem: String {
            switch self {
            case .imageEncoder: return "encoder"
            case .promptEncoder: return "prompt"
            case .maskDecoder: return "decoder"
            }
        }
    }

    struct PinnedFile: Sendable {
        let component: Component
        /// Path inside the `.mlpackage`, exactly as published.
        let packagePath: String
        let byteCount: Int64
        let sha256: String

        /// Flat download name; the service stores files side by side in one directory.
        var artifact: WhisperDownloadableModel {
            let kind = (packagePath as NSString).lastPathComponent
                .replacingOccurrences(of: ".", with: "-")
                .lowercased()
            let id = "sam21l-\(component.idStem)-\(kind)"
            var url = URL(string: "https://huggingface.co/\(SAM2ModelStore.repository)/resolve/\(SAM2ModelStore.revision)")!
                .appendingPathComponent("\(component.packageName).mlpackage")
            for part in packagePath.split(separator: "/") {
                url.appendPathComponent(String(part))
            }
            return WhisperDownloadableModel(
                id: id,
                title: "SAM 2.1 Large \(component.idStem) \(kind)",
                byteCount: byteCount,
                sha256: sha256,
                url: url,
                fileName: "\(id).bin"
            )
        }
    }

    static let repository = "apple/coreml-sam2.1-large"
    static let revision = "e830c0874326be7ada2bdc9dff23b7073f884a83"
    static let files: [PinnedFile] = [
        PinnedFile(component: .imageEncoder, packagePath: "Manifest.json", byteCount: 617,
                   sha256: "824ba98e9bf70d99139f69383284ca7a84b5666a5a54850b54a617c58fbecc63"),
        PinnedFile(component: .imageEncoder, packagePath: "Data/com.apple.CoreML/model.mlmodel", byteCount: 528_540,
                   sha256: "b382195d0c3e2a93798f39e36085a71e66b1525ebd679d23a1bc8466361028b8"),
        PinnedFile(component: .imageEncoder, packagePath: "Data/com.apple.CoreML/weights/weight.bin", byteCount: 444_351_360,
                   sha256: "a2908ac87bd862d756a4966c0ea9e710297bbc38b37b8c0243fc33dac5ff51d0"),
        PinnedFile(component: .promptEncoder, packagePath: "Manifest.json", byteCount: 617,
                   sha256: "babfa641ed5d14501a8036258561fe5fbcee90223f6045d92f64ca0d42e2e895"),
        PinnedFile(component: .promptEncoder, packagePath: "Data/com.apple.CoreML/model.mlmodel", byteCount: 20_618,
                   sha256: "3a83c167d8bd63e80f86349a78c2ab0527ce97eca1f848a4ce57fe5351241fa3"),
        PinnedFile(component: .promptEncoder, packagePath: "Data/com.apple.CoreML/weights/weight.bin", byteCount: 2_101_056,
                   sha256: "eadc79dd01eaf71001525a84bf835c8925d3a0463d1b34786bb6b734714fb0e7"),
        PinnedFile(component: .maskDecoder, packagePath: "Manifest.json", byteCount: 617,
                   sha256: "9b88413746456ef5e562dadd5676c3f2b391f51867ebd24c69e374033cbe094c"),
        PinnedFile(component: .maskDecoder, packagePath: "Data/com.apple.CoreML/model.mlmodel", byteCount: 75_167,
                   sha256: "71d343eb9464951bb6e7de6d8099c268b0dd2bdeb78e694e792b2562a5b55bea"),
        PinnedFile(component: .maskDecoder, packagePath: "Data/com.apple.CoreML/weights/weight.bin", byteCount: 10_222_400,
                   sha256: "d7ccf6fc95e4fe21dba407f0d97a5859c1abce0c31edf1befb14714cfac58a7f"),
    ]

    static var totalByteCount: Int64 { files.reduce(0) { $0 + $1.byteCount } }

    nonisolated(unsafe) static var rootOverride: URL?

    static var root: URL {
        rootOverride ?? AppPaths.applicationSupportDirectoryURL
            .appendingPathComponent("SAM2Models", isDirectory: true)
    }
    static var downloadDirectory: URL { root.appendingPathComponent("Downloads", isDirectory: true) }
    static var compiledDirectory: URL { root.appendingPathComponent("Compiled", isDirectory: true) }
    private static var revisionStamp: URL { compiledDirectory.appendingPathComponent("revision.txt") }

    static func compiledModelURL(_ component: Component) -> URL {
        compiledDirectory.appendingPathComponent("\(component.packageName).mlmodelc", isDirectory: true)
    }

    /// Cheap presence check: the stamp is written last, so a half-finished install never counts.
    static var isInstalled: Bool {
        guard let stamp = try? String(contentsOf: revisionStamp, encoding: .utf8),
              stamp.trimmingCharacters(in: .whitespacesAndNewlines) == revision else { return false }
        return Component.allCases.allSatisfy {
            FileManager.default.fileExists(atPath: compiledModelURL($0).path)
        }
    }

    /// Downloads, verifies, reassembles and compiles the three models, then publishes them in one
    /// directory swap. `progress` covers the download (0...0.95) and compilation (to 1).
    static func install(progress: @escaping @Sendable (Double) -> Void) async throws {
        let service = WhisperModelDownloadService(directory: downloadDirectory, maximumModelByteCount: 600_000_000)
        let total = Double(totalByteCount)
        var completed: Int64 = 0
        var downloaded: [(PinnedFile, URL)] = []
        for file in files {
            let base = Double(completed)
            let size = Double(file.byteCount)
            let url = try await service.download(file.artifact) { fraction in
                progress((base + fraction * size) / total * 0.95)
            }
            downloaded.append((file, url))
            completed += file.byteCount
        }

        let manager = FileManager.default
        let staging = root.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: staging) }
        let stagedCompiled = staging.appendingPathComponent("Compiled", isDirectory: true)
        try manager.createDirectory(at: stagedCompiled, withIntermediateDirectories: true)

        for component in Component.allCases {
            try Task.checkCancellation()
            let package = staging.appendingPathComponent("\(component.packageName).mlpackage", isDirectory: true)
            for (file, source) in downloaded where file.component == component {
                let destination = package.appendingPathComponent(file.packagePath)
                try manager.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try manager.copyItem(at: source, to: destination)
            }
            let compiled = try await MLModel.compileModel(at: package)
            try Task.checkCancellation()
            try manager.moveItem(
                at: compiled,
                to: stagedCompiled.appendingPathComponent("\(component.packageName).mlmodelc", isDirectory: true)
            )
        }
        try Task.checkCancellation()
        try Data(revision.utf8).write(to: stagedCompiled.appendingPathComponent("revision.txt"))

        try Task.checkCancellation()
        SAM2Segmenter.shared.unloadModels()
        if manager.fileExists(atPath: compiledDirectory.path) {
            _ = try manager.replaceItemAt(compiledDirectory, withItemAt: stagedCompiled)
        } else {
            try manager.moveItem(at: stagedCompiled, to: compiledDirectory)
        }

        // Only the compiled models are loaded; the verified downloads are no longer needed.
        for file in files {
            try? await service.remove(file.artifact)
        }
        // Warm up Core ML's Neural Engine compilation cache during install rather than on the first click.
        try Task.checkCancellation()
        let encoderConfig = MLModelConfiguration()
        encoderConfig.computeUnits = .all
        _ = try? MLModel(contentsOf: compiledModelURL(.imageEncoder), configuration: encoderConfig)
        try Task.checkCancellation()
        progress(1)
    }

    static func remove() throws {
        SAM2Segmenter.shared.unloadModels()
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }
}

/// Compatibility shim forwarding to `AIMaskModelManager.shared` for the SAM 2.1 Large model.
@MainActor
final class SAM2ModelManager {
    static let shared = SAM2ModelManager()

    var isInstalled: Bool { AIMaskModelManager.shared.isInstalled(.object) }
    var downloadSizeText: String { AIMaskModelKind.object.downloadSizeText }
    func download() { AIMaskModelManager.shared.download(.object) }
    func cancel() { AIMaskModelManager.shared.cancel(.object) }
    func remove() { AIMaskModelManager.shared.remove(.object) }
}
