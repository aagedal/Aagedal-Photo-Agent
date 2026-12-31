import Foundation
import Combine
import CoreML
import CryptoKit

nonisolated struct AuraFaceDistributionDescriptor: Codable, Equatable, Sendable {
    struct PackageFile: Codable, Equatable, Sendable {
        let byteCount: Int64
        let sha256: String
    }

    struct Archive: Codable, Equatable, Sendable {
        let fileName: String
        let byteCount: Int64
        let sha256: String
    }

    let schemaVersion: Int
    let componentID: String
    let modelVersion: String
    let embeddingVersion: Int
    let packageDirectory: String
    let packageFiles: [String: PackageFile]
    let archive: Archive
    let downloadURL: URL

    /// Schema 2 signs precisely these compact UTF-8 bytes, with no trailing newline.
    func canonicalData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

nonisolated struct AuraFacePinnedInstallReceipt: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let componentID: String
    let modelVersion: String
    let embeddingVersion: Int
    let repository: String
    let revision: String
    let packageDirectory: String
    let packageFiles: [String: AuraFaceDistributionDescriptor.PackageFile]
}

nonisolated struct AuraFaceHTTPPayload: Sendable {
    let data: Data
    let statusCode: Int
}

nonisolated enum AuraFaceComponentError: LocalizedError, Equatable {
    case invalidServerResponse
    case redirectedResponse
    case responseTooLarge
    case invalidDescriptorSignature
    case invalidDescriptor(String)
    case incompatibleEmbeddingVersion(required: Int, supported: Int)
    case archiveSizeMismatch
    case archiveHashMismatch
    case packageFileSetMismatch
    case packageHashMismatch(String)
    case invalidArchive
    case unsafeArchive
    case io
    case installationFailed

    var errorDescription: String? {
        switch self {
        case .invalidServerResponse:
            String(localized: "The AuraFace download server returned an invalid response.")
        case .redirectedResponse:
            String(localized: "The AuraFace server redirected a fixed download URL.")
        case .responseTooLarge:
            String(localized: "The AuraFace response exceeded its allowed size.")
        case .invalidDescriptorSignature:
            String(localized: "The AuraFace manifest signature is invalid. The model was not installed.")
        case .invalidDescriptor(let reason):
            String(localized: "The AuraFace manifest is invalid: \(reason)")
        case .incompatibleEmbeddingVersion(let required, let supported):
            String(localized: "AuraFace embedding version \(required) is not compatible with this app (version \(supported)).")
        case .archiveSizeMismatch:
            String(localized: "The AuraFace download size did not match its signed manifest.")
        case .archiveHashMismatch:
            String(localized: "The AuraFace download hash did not match its signed manifest.")
        case .packageFileSetMismatch:
            String(localized: "The AuraFace package contains an unexpected file set.")
        case .packageHashMismatch(let path):
            String(localized: "The AuraFace package hash did not match for \(path).")
        case .invalidArchive:
            String(localized: "The AuraFace archive is not a valid bounded ZIP32 package.")
        case .unsafeArchive:
            String(localized: "The AuraFace archive contains an unsafe entry or destination.")
        case .io:
            String(localized: "The AuraFace archive could not be accessed safely.")
        case .installationFailed:
            String(localized: "AuraFace could not be installed. The previous version was restored.")
        }
    }
}

/// Injectable file/network boundary used by focused tests to force failures at every
/// destructive edge. Production uses a private staging directory on the same volume as
/// the installed component, so directory moves are atomic.
nonisolated struct AuraFaceComponentIO: @unchecked Sendable {
    var fetch: @Sendable (URL) async throws -> AuraFaceHTTPPayload
    var createDirectory: @Sendable (URL) throws -> Void
    var write: @Sendable (Data, URL) throws -> Void
    var read: @Sendable (URL) throws -> Data
    var move: @Sendable (URL, URL) throws -> Void
    var remove: @Sendable (URL) throws -> Void
    var fileExists: @Sendable (URL) -> Bool
    var regularFiles: @Sendable (URL) throws -> [URL]
    var extractArchive: @Sendable (URL, URL) throws -> Void
    var compileModel: @Sendable (URL, URL) throws -> Void

    static let live = AuraFaceComponentIO(
        fetch: { url in
            try await AuraFaceBoundedHTTP.fetch(url)
        },
        createDirectory: { url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        },
        write: { data, url in try data.write(to: url, options: [.atomic]) },
        read: { try Data(contentsOf: $0, options: [.mappedIfSafe]) },
        move: { try FileManager.default.moveItem(at: $0, to: $1) },
        remove: { try FileManager.default.removeItem(at: $0) },
        fileExists: { FileManager.default.fileExists(atPath: $0.path) },
        regularFiles: { root in
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: []
            ) else { return [] }
            var files: [URL] = []
            for case let url as URL in enumerator {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if values.isSymbolicLink == true {
                    throw AuraFaceComponentError.packageFileSetMismatch
                }
                if values.isRegularFile == true { files.append(url) }
            }
            return files
        },
        extractArchive: { archive, destination in
            let admitted = try AuraFaceZIPArchive(url: archive)
            try admitted.extract(to: destination)
        },
        compileModel: { package, destination in
            let compiled = try MLModel.compileModel(at: package)
            try FileManager.default.moveItem(at: compiled, to: destination)
        }
    )
}

nonisolated enum AuraFaceComponentStore {
    struct PinnedFile: Equatable, Sendable {
        let id: String
        let title: String
        /// Relative path inside `AuraFaceR100.mlpackage`.
        let relativePath: String
        let byteCount: Int64
        let sha256: String

        var artifact: WhisperDownloadableModel {
            var url = URL(string: "https://huggingface.co/\(AuraFaceComponentStore.huggingFaceRepository)/resolve/\(AuraFaceComponentStore.huggingFaceRevision)")!
                .appendingPathComponent(AuraFaceComponentStore.packageDirectory)
            for part in relativePath.split(separator: "/") {
                url.appendPathComponent(String(part))
            }
            return WhisperDownloadableModel(
                id: id,
                title: title,
                byteCount: byteCount,
                sha256: sha256,
                url: url,
                fileName: "\(id).bin"
            )
        }
    }

    static let huggingFaceRepository = "taagedal/auraface-r100-coreml"
    static let huggingFaceRevision = "e047b6958b26da0db5d090955e565c259f77e820"
    static let pinnedRevisionFile = "pinned-revision.json"
    static let pinnedFiles: [PinnedFile] = [
        PinnedFile(
            id: "auraface-r100-manifest-json",
            title: String(localized: "AuraFace R100 manifest"),
            relativePath: "Manifest.json",
            byteCount: 617,
            sha256: "d2d7d38c9b21464299e620f0b87bf8037fde9d776174b9fc871508c4eb92be0a"
        ),
        PinnedFile(
            id: "auraface-r100-model-mlmodel",
            title: String(localized: "AuraFace R100 graph"),
            relativePath: "Data/com.apple.CoreML/model.mlmodel",
            byteCount: 254_596,
            sha256: "b60588562fd76717d0d6ddcfcb8a4bf2d2bda3d61b356721b379318adf366f85"
        ),
        PinnedFile(
            id: "auraface-r100-weight-bin",
            title: String(localized: "AuraFace R100 weights"),
            relativePath: "Data/com.apple.CoreML/weights/weight.bin",
            byteCount: 130_342_208,
            sha256: "c189aaf7d6758dafb1603b4ea7f7c2161b69639434ddbce800e0cc632b26d7e0"
        ),
    ]
    static var totalPinnedByteCount: Int64 {
        pinnedFiles.reduce(0) { $0 + $1.byteCount }
    }
    static var expectedPinnedPackageFiles: [String: AuraFaceDistributionDescriptor.PackageFile] {
        Dictionary(uniqueKeysWithValues: pinnedFiles.map {
            ($0.relativePath, AuraFaceDistributionDescriptor.PackageFile(byteCount: $0.byteCount, sha256: $0.sha256))
        })
    }

    static let maximumDescriptorBytes = 16_384
    static let maximumPackageFileBytes: Int64 = 192 * 1_048_576
    static let maximumArchiveBytes: Int64 = 256 * 1_048_576
    static let componentID = "auraface-r100-coreml"
    static let packageDirectory = "AuraFaceR100.mlpackage"
    static let compiledDirectory = "AuraFaceR100.mlmodelc"
    static let descriptorFile = "distribution.json"
    static let signatureFile = "distribution.json.sig"
    static let expectedPackageFiles: Set<String> = [
        "Data/com.apple.CoreML/model.mlmodel",
        "Data/com.apple.CoreML/weights/weight.bin",
        "Manifest.json",
    ]
    static let descriptorURL = URL(
        string: "https://aagedal.me/models/auraface/AuraFaceR100.distribution.json"
    )!
    static let signatureURL = URL(
        string: "https://aagedal.me/models/auraface/AuraFaceR100.distribution.json.sig"
    )!

    nonisolated(unsafe) static var rootOverride: URL?

    static var root: URL {
        rootOverride ?? AppPaths.applicationSupport
            .appendingPathComponent("Components/AuraFace", isDirectory: true)
    }

    static var current: URL { root.appendingPathComponent("current", isDirectory: true) }
    static var rollback: URL { root.appendingPathComponent("rollback", isDirectory: true) }
    static var downloads: URL { root.appendingPathComponent("Downloads", isDirectory: true) }

    static func productionPublicKeyData(bundle: Bundle = .main) -> Data? {
        publicKeyData(infoDictionary: bundle.infoDictionary ?? [:])
    }

    static func publicKeyData(infoDictionary: [String: Any]) -> Data? {
        guard let encoded = infoDictionary["AuraFaceDistributionPublicEd25519Key"] as? String,
              let data = Data(base64Encoded: encoded), data.count == 32 else { return nil }
        return data
    }

    static func verifySignedDescriptor(
        _ descriptorData: Data,
        signatureData: Data,
        publicKeyData: Data
    ) throws -> AuraFaceDistributionDescriptor {
        guard !descriptorData.isEmpty, descriptorData.count <= maximumDescriptorBytes else {
            throw AuraFaceComponentError.invalidDescriptor("descriptor exceeds size limit")
        }
        var encodedSignature = signatureData
        if encodedSignature.last == 10 { encodedSignature.removeLast() }
        guard encodedSignature.count == 88,
              let signature = Data(base64Encoded: encodedSignature), signature.count == 64,
              signature.base64EncodedData() == encodedSignature,
              publicKeyData.count == 32,
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData),
              publicKey.isValidSignature(signature, for: descriptorData) else {
            throw AuraFaceComponentError.invalidDescriptorSignature
        }

        let descriptor: AuraFaceDistributionDescriptor
        do {
            descriptor = try JSONDecoder().decode(AuraFaceDistributionDescriptor.self, from: descriptorData)
        } catch {
            throw AuraFaceComponentError.invalidDescriptor("values could not be decoded")
        }
        // Typed re-encoding rejects unknown/duplicate keys at every nesting level,
        // alternate escapes/numeric spellings, whitespace and URL normalization.
        guard try descriptor.canonicalData() == descriptorData else {
            throw AuraFaceComponentError.invalidDescriptor("descriptor must use exact canonical JSON")
        }
        try validate(descriptor)
        return descriptor
    }

    static func validate(_ descriptor: AuraFaceDistributionDescriptor) throws {
        guard descriptor.schemaVersion == 2,
              descriptor.componentID == componentID,
              !descriptor.modelVersion.isEmpty,
              descriptor.modelVersion.utf8.count <= 128,
              descriptor.embeddingVersion > 0,
              descriptor.packageDirectory == packageDirectory,
              Set(descriptor.packageFiles.keys) == expectedPackageFiles,
              descriptor.packageFiles.values.allSatisfy({
                  $0.byteCount > 0 && $0.byteCount <= maximumPackageFileBytes
                      && isLowercaseSHA256($0.sha256)
              }),
              descriptor.archive.fileName == "AuraFaceR100.mlpackage.zip",
              descriptor.archive.byteCount > 0,
              descriptor.archive.byteCount <= maximumArchiveBytes,
              isLowercaseSHA256(descriptor.archive.sha256),
              isAllowedDownloadURL(descriptor.downloadURL) else {
            throw AuraFaceComponentError.invalidDescriptor("identity, hashes, size, or HTTPS URL is invalid")
        }
        // Per-file bounds above make this sum safe from overflow.
        guard descriptor.packageFiles.values.reduce(Int64(0), { $0 + $1.byteCount }) <= maximumArchiveBytes else {
            throw AuraFaceComponentError.invalidDescriptor("package exceeds size limit")
        }
        guard descriptor.embeddingVersion == FaceRecognitionDefaults.embeddingVersion else {
            throw AuraFaceComponentError.incompatibleEmbeddingVersion(
                required: descriptor.embeddingVersion,
                supported: FaceRecognitionDefaults.embeddingVersion
            )
        }
    }

    static func isAllowedDownloadURL(_ url: URL) -> Bool {
        let value = url.absoluteString
        guard let prefix = ["https://aagedal.me/", "https://www.aagedal.me/"]
            .first(where: { value.hasPrefix($0) }) else { return false }
        let path = "/" + String(value.dropFirst(prefix.count))
        guard !path.hasSuffix("/"),
              let lastComponent = path.split(separator: "/").last,
              lastComponent == "AuraFaceR100.mlpackage.zip" else { return false }
        // Match the producer's literal ASCII URL policy. In particular, ports,
        // credentials, alternate host spellings, query/fragment and backslashes fail.
        let pattern = #"\A(?:[A-Za-z0-9._~!$&'()*+,;=:@/-]|%[0-9A-Fa-f]{2})+\z"#
        return path.range(of: pattern, options: .regularExpression) != nil
    }

    static func verifyPackage(
        at package: URL,
        descriptor: AuraFaceDistributionDescriptor,
        io: AuraFaceComponentIO
    ) throws {
        let packagePath = package.standardizedFileURL.path
        let files = try io.regularFiles(package)
        let relativeFiles = Set(files.map { file -> String in
            let path = file.standardizedFileURL.path
            guard path.hasPrefix(packagePath + "/") else { return "" }
            return String(path.dropFirst(packagePath.count + 1))
        })
        guard relativeFiles == expectedPackageFiles else {
            throw AuraFaceComponentError.packageFileSetMismatch
        }
        for relative in expectedPackageFiles.sorted() {
            let data = try io.read(package.appendingPathComponent(relative))
            let actual = Data(SHA256.hash(data: data)).lowercaseHexString
            guard let declaration = descriptor.packageFiles[relative],
                  Int64(data.count) == declaration.byteCount,
                  actual == declaration.sha256 else {
                throw AuraFaceComponentError.packageHashMismatch(relative)
            }
        }
    }

    static func verifyPinnedPackage(
        at package: URL,
        files expectedFiles: [PinnedFile] = pinnedFiles,
        io: AuraFaceComponentIO
    ) throws {
        let packagePath = package.standardizedFileURL.path
        let files = try io.regularFiles(package)
        let relativeFiles = Set(files.map { file -> String in
            let path = file.standardizedFileURL.path
            guard path.hasPrefix(packagePath + "/") else { return "" }
            return String(path.dropFirst(packagePath.count + 1))
        })
        let expectedMap = Dictionary(uniqueKeysWithValues: expectedFiles.map { ($0.relativePath, $0) })
        guard relativeFiles == Set(expectedMap.keys) else {
            throw AuraFaceComponentError.packageFileSetMismatch
        }
        for relative in expectedMap.keys.sorted() {
            let data = try io.read(package.appendingPathComponent(relative))
            let actual = Data(SHA256.hash(data: data)).lowercaseHexString
            guard let declaration = expectedMap[relative],
                  Int64(data.count) == declaration.byteCount,
                  actual == declaration.sha256 else {
                throw AuraFaceComponentError.packageHashMismatch(relative)
            }
        }
    }

    static func verifyInstalledPinnedDirectory(
        _ directory: URL,
        io: AuraFaceComponentIO
    ) throws -> AuraFacePinnedInstallReceipt {
        let receiptData = try io.read(directory.appendingPathComponent(pinnedRevisionFile))
        let receipt = try JSONDecoder().decode(AuraFacePinnedInstallReceipt.self, from: receiptData)
        guard receipt.schemaVersion == 1,
              receipt.componentID == componentID,
              receipt.modelVersion == CoreMLFaceEmbedder.modelVersion,
              receipt.embeddingVersion == FaceRecognitionDefaults.embeddingVersion,
              receipt.repository == huggingFaceRepository,
              receipt.revision == huggingFaceRevision,
              receipt.packageDirectory == packageDirectory,
              receipt.packageFiles == expectedPinnedPackageFiles else {
            throw AuraFaceComponentError.invalidDescriptor("pinned install receipt does not match current release")
        }
        let compiled = directory.appendingPathComponent(compiledDirectory, isDirectory: true)
        guard io.fileExists(compiled) else {
            throw AuraFaceComponentError.installationFailed
        }
        return receipt
    }

    fileprivate static func verifyInstalledDirectory(
        _ directory: URL,
        publicKeyData: Data,
        io: AuraFaceComponentIO
    ) throws -> AuraFaceDistributionDescriptor {
        let descriptorData = try io.read(directory.appendingPathComponent(descriptorFile))
        let signatureData = try io.read(directory.appendingPathComponent(signatureFile))
        let descriptor = try verifySignedDescriptor(
            descriptorData,
            signatureData: signatureData,
            publicKeyData: publicKeyData
        )
        try verifyPackage(
            at: directory.appendingPathComponent(packageDirectory, isDirectory: true),
            descriptor: descriptor,
            io: io
        )
        return descriptor
    }

    private static func isLowercaseSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

actor AuraFaceComponentInstaller {
    typealias PinnedFileDownloader = @Sendable (
        WhisperDownloadableModel,
        URL,
        @escaping @Sendable (Double) -> Void
    ) async throws -> URL

    private let io: AuraFaceComponentIO
    private let publicKeyData: Data?
    private let root: URL
    private let pinnedFiles: [AuraFaceComponentStore.PinnedFile]
    private let pinnedFileDownloader: PinnedFileDownloader

    init(
        io: AuraFaceComponentIO = .live,
        publicKeyData: Data? = AuraFaceComponentStore.productionPublicKeyData(),
        root: URL = AuraFaceComponentStore.root,
        pinnedFiles: [AuraFaceComponentStore.PinnedFile] = AuraFaceComponentStore.pinnedFiles,
        pinnedFileDownloader: PinnedFileDownloader? = nil
    ) throws {
        guard let publicKeyData, publicKeyData.count == 32 else {
            throw AuraFaceComponentError.invalidDescriptorSignature
        }
        self.io = io
        self.publicKeyData = publicKeyData
        self.root = root
        self.pinnedFiles = pinnedFiles
        self.pinnedFileDownloader = pinnedFileDownloader ?? Self.livePinnedFileDownloader
    }

    private init(
        pinnedIO io: AuraFaceComponentIO,
        root: URL,
        pinnedFiles: [AuraFaceComponentStore.PinnedFile],
        pinnedFileDownloader: @escaping PinnedFileDownloader
    ) {
        self.io = io
        self.publicKeyData = nil
        self.root = root
        self.pinnedFiles = pinnedFiles
        self.pinnedFileDownloader = pinnedFileDownloader
    }

    /// Creates an installer configured for the immutable Hugging Face pinned download path
    /// (does not require an Ed25519 manifest key).
    static func pinned(
        io: AuraFaceComponentIO = .live,
        root: URL = AuraFaceComponentStore.root,
        pinnedFiles: [AuraFaceComponentStore.PinnedFile] = AuraFaceComponentStore.pinnedFiles,
        pinnedFileDownloader: PinnedFileDownloader? = nil
    ) -> AuraFaceComponentInstaller {
        AuraFaceComponentInstaller(
            pinnedIO: io,
            root: root,
            pinnedFiles: pinnedFiles,
            pinnedFileDownloader: pinnedFileDownloader ?? Self.livePinnedFileDownloader
        )
    }

    private static let livePinnedFileDownloader: PinnedFileDownloader = { artifact, directory, progress in
        let service = WhisperModelDownloadService(
            directory: directory,
            maximumModelByteCount: AuraFaceComponentStore.maximumArchiveBytes
        )
        return try await service.download(artifact, progress: progress)
    }

    /// Downloads every pinned `.mlpackage` file from Hugging Face, verifies exact sizes and
    /// SHA-256 digests, compiles the Core ML model locally, and atomically publishes `current`.
    func downloadPinnedHuggingFaceAndInstall(
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> AuraFacePinnedInstallReceipt {
        try Task.checkCancellation()
        try io.createDirectory(root)
        let downloadsDirectory = root.appendingPathComponent("Downloads", isDirectory: true)
        let totalBytes = Double(max(pinnedFiles.reduce(Int64(0)) { $0 + $1.byteCount }, 1))
        let downloadWeight = 0.95
        var completedBytes: Int64 = 0
        var downloadedFiles: [(AuraFaceComponentStore.PinnedFile, URL)] = []

        progress?(0)
        for file in pinnedFiles {
            try Task.checkCancellation()
            let base = Double(completedBytes)
            let size = Double(file.byteCount)
            let localURL = try await pinnedFileDownloader(file.artifact, downloadsDirectory) { fraction in
                let clamped = min(max(fraction, 0), 1)
                progress?((base + clamped * size) / totalBytes * downloadWeight)
            }
            downloadedFiles.append((file, localURL))
            completedBytes += file.byteCount
        }
        progress?(downloadWeight)

        let transaction = root.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try io.createDirectory(transaction)
        defer { try? io.remove(transaction) }

        let stagedPackage = transaction.appendingPathComponent(
            AuraFaceComponentStore.packageDirectory,
            isDirectory: true
        )
        for (file, sourceURL) in downloadedFiles {
            try Task.checkCancellation()
            let destination = stagedPackage.appendingPathComponent(file.relativePath)
            try io.createDirectory(destination.deletingLastPathComponent())
            let data = try io.read(sourceURL)
            try io.write(data, destination)
        }
        try AuraFaceComponentStore.verifyPinnedPackage(at: stagedPackage, files: pinnedFiles, io: io)

        let candidate = transaction.appendingPathComponent("candidate", isDirectory: true)
        try io.createDirectory(candidate)
        let compiled = candidate.appendingPathComponent(
            AuraFaceComponentStore.compiledDirectory,
            isDirectory: true
        )
        try io.compileModel(stagedPackage, compiled)
        try Task.checkCancellation()

        let receipt = AuraFacePinnedInstallReceipt(
            schemaVersion: 1,
            componentID: AuraFaceComponentStore.componentID,
            modelVersion: CoreMLFaceEmbedder.modelVersion,
            embeddingVersion: FaceRecognitionDefaults.embeddingVersion,
            repository: AuraFaceComponentStore.huggingFaceRepository,
            revision: AuraFaceComponentStore.huggingFaceRevision,
            packageDirectory: AuraFaceComponentStore.packageDirectory,
            packageFiles: Dictionary(uniqueKeysWithValues: pinnedFiles.map {
                ($0.relativePath, AuraFaceDistributionDescriptor.PackageFile(byteCount: $0.byteCount, sha256: $0.sha256))
            })
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let receiptData = try encoder.encode(receipt)
        try io.write(receiptData, candidate.appendingPathComponent(AuraFaceComponentStore.pinnedRevisionFile))

        try commit(candidate: candidate)
        if io.fileExists(downloadsDirectory) {
            try? io.remove(downloadsDirectory)
        }
        progress?(1.0)
        return receipt
    }

    func downloadAndInstall() async throws -> AuraFaceDistributionDescriptor {
        try Task.checkCancellation()
        guard let publicKeyData else {
            throw AuraFaceComponentError.invalidDescriptorSignature
        }
        let descriptorPayload = try await fetch(AuraFaceComponentStore.descriptorURL)
        let signaturePayload = try await fetch(AuraFaceComponentStore.signatureURL)
        let descriptor = try AuraFaceComponentStore.verifySignedDescriptor(
            descriptorPayload.data,
            signatureData: signaturePayload.data,
            publicKeyData: publicKeyData
        )
        let archivePayload = try await fetch(descriptor.downloadURL)
        return try install(
            descriptorData: descriptorPayload.data,
            signatureData: signaturePayload.data,
            archiveData: archivePayload.data
        )
    }

    func install(
        descriptorData: Data,
        signatureData: Data,
        archiveData: Data
    ) throws -> AuraFaceDistributionDescriptor {
        try Task.checkCancellation()
        guard let publicKeyData else {
            throw AuraFaceComponentError.invalidDescriptorSignature
        }
        let descriptor = try AuraFaceComponentStore.verifySignedDescriptor(
            descriptorData,
            signatureData: signatureData,
            publicKeyData: publicKeyData
        )
        guard archiveData.count == descriptor.archive.byteCount else {
            throw AuraFaceComponentError.archiveSizeMismatch
        }
        let archiveHash = Data(SHA256.hash(data: archiveData)).lowercaseHexString
        guard archiveHash == descriptor.archive.sha256 else {
            throw AuraFaceComponentError.archiveHashMismatch
        }

        try io.createDirectory(root)
        let transaction = root.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try io.createDirectory(transaction)
        defer { try? io.remove(transaction) }

        let archive = transaction.appendingPathComponent(descriptor.archive.fileName)
        try io.write(archiveData, archive)
        let extracted = transaction.appendingPathComponent("extracted", isDirectory: true)
        try io.extractArchive(archive, extracted)
        try Task.checkCancellation()
        let package = extracted.appendingPathComponent(descriptor.packageDirectory, isDirectory: true)
        try AuraFaceComponentStore.verifyPackage(at: package, descriptor: descriptor, io: io)

        let candidate = transaction.appendingPathComponent("candidate", isDirectory: true)
        try io.createDirectory(candidate)
        try io.move(package, candidate.appendingPathComponent(AuraFaceComponentStore.packageDirectory))
        try io.compileModel(
            candidate.appendingPathComponent(AuraFaceComponentStore.packageDirectory),
            candidate.appendingPathComponent(AuraFaceComponentStore.compiledDirectory)
        )
        try Task.checkCancellation()
        try io.write(descriptorData, candidate.appendingPathComponent(AuraFaceComponentStore.descriptorFile))
        try io.write(signatureData, candidate.appendingPathComponent(AuraFaceComponentStore.signatureFile))

        try commit(candidate: candidate)
        return descriptor
    }

    func removeInstalledComponent() throws {
        let current = root.appendingPathComponent("current", isDirectory: true)
        let rollback = root.appendingPathComponent("rollback", isDirectory: true)
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        if io.fileExists(current) { try io.remove(current) }
        if io.fileExists(rollback) { try io.remove(rollback) }
        if io.fileExists(downloads) { try io.remove(downloads) }
    }

    private func fetch(_ url: URL) async throws -> AuraFaceHTTPPayload {
        try Task.checkCancellation()
        let limit = try AuraFaceBoundedHTTP.limit(for: url)
        let payload = try await io.fetch(url)
        try Task.checkCancellation()
        guard payload.data.count <= limit else { throw AuraFaceComponentError.responseTooLarge }
        guard (200..<300).contains(payload.statusCode) else {
            throw AuraFaceComponentError.invalidServerResponse
        }
        return payload
    }

    private func commit(candidate: URL) throws {
        let current = root.appendingPathComponent("current", isDirectory: true)
        let rollback = root.appendingPathComponent("rollback", isDirectory: true)
        let priorRollback = candidate.deletingLastPathComponent()
            .appendingPathComponent("prior-rollback", isDirectory: true)
        var movedPriorRollback = false
        var movedCurrent = false
        do {
            if io.fileExists(rollback) {
                try io.move(rollback, priorRollback)
                movedPriorRollback = true
            }
            if io.fileExists(current) {
                try io.move(current, rollback)
                movedCurrent = true
            }
            try io.move(candidate, current)
        } catch {
            if movedCurrent, io.fileExists(rollback), !io.fileExists(current) {
                try? io.move(rollback, current)
            }
            if movedPriorRollback, io.fileExists(priorRollback), !io.fileExists(rollback) {
                try? io.move(priorRollback, rollback)
            }
            throw AuraFaceComponentError.installationFailed
        }
    }
}

nonisolated enum AuraFaceComponentSource: Equatable, Sendable {
    case none
    case bundled
    case downloaded
}

nonisolated struct AuraFaceComponentSnapshot: Equatable, Sendable {
    let availability: FaceRecognitionModelAvailability
    let source: AuraFaceComponentSource
}

/// One immutable answer from the model-component filesystem boundary. The model URL is
/// published to the embedder only after the bundled model or a signed downloaded component
/// has been resolved completely.
nonisolated struct AuraFaceComponentResolution: Equatable, Sendable {
    let snapshot: AuraFaceComponentSnapshot
    let modelURL: URL?

    static let checking = AuraFaceComponentResolution(
        snapshot: AuraFaceComponentSnapshot(availability: .checking, source: .none),
        modelURL: nil
    )

    static func current(
        bundle: Bundle = .main,
        publicKeyData: Data? = AuraFaceComponentStore.productionPublicKeyData(),
        io: AuraFaceComponentIO = .live,
        bundledModelURL: @Sendable (Bundle) -> URL? = { CoreMLFaceEmbedder.bundledModelURL(bundle: $0) }
    ) -> AuraFaceComponentResolution {
        if let bundled = bundledModelURL(bundle) {
            return AuraFaceComponentResolution(
                snapshot: AuraFaceComponentSnapshot(
                    availability: .ready(version: CoreMLFaceEmbedder.modelVersion),
                    source: .bundled
                ),
                modelURL: bundled
            )
        }
        if let receipt = try? AuraFaceComponentStore.verifyInstalledPinnedDirectory(
            AuraFaceComponentStore.current,
            io: io
        ) {
            let compiled = AuraFaceComponentStore.current.appendingPathComponent(
                AuraFaceComponentStore.compiledDirectory,
                isDirectory: true
            )
            return AuraFaceComponentResolution(
                snapshot: AuraFaceComponentSnapshot(
                    availability: .ready(version: receipt.modelVersion),
                    source: .downloaded
                ),
                modelURL: compiled
            )
        }
        if let publicKeyData,
           let descriptor = try? AuraFaceComponentStore.verifyInstalledDirectory(
               AuraFaceComponentStore.current,
               publicKeyData: publicKeyData,
               io: io
           ) {
            let compiled = AuraFaceComponentStore.current.appendingPathComponent(
                AuraFaceComponentStore.compiledDirectory,
                isDirectory: true
            )
            if io.fileExists(compiled) {
                return AuraFaceComponentResolution(
                    snapshot: AuraFaceComponentSnapshot(
                        availability: .ready(version: descriptor.modelVersion),
                        source: .downloaded
                    ),
                    modelURL: compiled
                )
            }
        }
        return AuraFaceComponentResolution(
            snapshot: AuraFaceComponentSnapshot(availability: .notInstalled, source: .none),
            modelURL: nil
        )
    }
}

/// Serializes potentially expensive installed-package enumeration, reads, and hashes away from
/// MainActor callers. Cancellation is sampled around the synchronous resolver; a cancelled probe
/// never publishes its result.
actor AuraFaceComponentProbeService {
    typealias Resolver = @Sendable () -> AuraFaceComponentResolution

    private let resolver: Resolver

    init(resolver: @escaping Resolver = { AuraFaceComponentResolution.current() }) {
        self.resolver = resolver
    }

    func resolve() throws -> AuraFaceComponentResolution {
        try Task.checkCancellation()
        let resolution = resolver()
        try Task.checkCancellation()
        return resolution
    }
}

@MainActor
final class AuraFaceComponentManager: ObservableObject {
    static let shared = AuraFaceComponentManager()

    @Published private(set) var availability: FaceRecognitionModelAvailability
    @Published private(set) var source: AuraFaceComponentSource
    @Published private(set) var lastError: String?

    private let installerFactory: () throws -> AuraFaceComponentInstaller
    private let probeService: AuraFaceComponentProbeService
    private let modelPublisher: @MainActor @Sendable (URL?) -> Void
    private let userDefaults: UserDefaults
    private let allowsAutomaticDownload: Bool
    private var requestID = UUID()
    private var operationTask: Task<Void, Never>?

    init(
        installerFactory: @escaping () throws -> AuraFaceComponentInstaller = {
            AuraFaceComponentInstaller.pinned()
        },
        initialSnapshot: AuraFaceComponentSnapshot? = nil,
        probeService: AuraFaceComponentProbeService = AuraFaceComponentProbeService(),
        modelPublisher: @escaping @MainActor @Sendable (URL?) -> Void = {
            CoreMLFaceEmbedder.shared.publishResolvedModelURL($0)
        },
        userDefaults: UserDefaults = AppDefaults.store,
        allowsAutomaticDownload: Bool = !AppPaths.isTestProcess
    ) {
        self.installerFactory = installerFactory
        self.probeService = probeService
        self.modelPublisher = modelPublisher
        self.userDefaults = userDefaults
        self.allowsAutomaticDownload = allowsAutomaticDownload
        let snapshot = initialSnapshot ?? AuraFaceComponentResolution.checking.snapshot
        availability = snapshot.availability
        source = snapshot.source
        if initialSnapshot == nil {
            startProbe()
        }
    }

    var isDownloading: Bool {
        if case .downloading = availability { return true }
        return false
    }

    var downloadProgress: Double? {
        if case .downloading(let progress) = availability {
            return min(max(progress, 0), 1)
        }
        return nil
    }

    var canDownload: Bool {
        guard source == .none else { return false }
        switch availability {
        case .notInstalled, .offline, .verificationFailed:
            return true
        case .checking, .downloading, .ready, .updateAvailable, .incompatible:
            return false
        }
    }

    var canRemove: Bool {
        source == .downloaded && availability.isAvailable
    }

    /// Re-resolves installed state without blocking the main actor. Replacement requests cancel
    /// and identity-invalidate older probes so a late result cannot roll back newer state.
    func refresh() {
        availability = .checking
        source = .none
        lastError = nil
        startProbe()
    }

    /// Starts a background download after first paint when the model is not yet installed and the
    /// user has not explicitly removed it in Settings. Returns once the initial probe settles and
    /// any download task has been launched (does not wait for the transfer to finish).
    func startBackgroundDownloadIfNeeded() async {
        guard allowsAutomaticDownload else { return }
        if case .checking = availability {
            await operationTask?.value
        }
        guard source == .none,
              !userDefaults.bool(forKey: UserDefaultsKeys.auraFaceUserRemoved) else {
            return
        }
        switch availability {
        case .notInstalled, .offline:
            startDownload(userInitiated: false)
        case .checking, .downloading, .ready, .updateAvailable, .incompatible, .verificationFailed:
            break
        }
    }

    private func startProbe() {
        operationTask?.cancel()
        let id = UUID()
        requestID = id
        operationTask = Task { [weak self, probeService] in
            do {
                let resolution = try await probeService.resolve()
                guard let self, self.requestID == id, !Task.isCancelled else { return }
                self.publish(resolution)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.requestID == id, !Task.isCancelled else { return }
                self.source = .none
                self.availability = .verificationFailed
                self.lastError = error.localizedDescription
            }
        }
    }

    private func publish(_ resolution: AuraFaceComponentResolution) {
        modelPublisher(resolution.modelURL)
        availability = resolution.snapshot.availability
        source = resolution.snapshot.source
        lastError = nil
    }

    func downloadConfirmed() {
        guard canDownload else { return }
        userDefaults.set(false, forKey: UserDefaultsKeys.auraFaceUserRemoved)
        startDownload(userInitiated: true)
    }

    private func startDownload(userInitiated: Bool) {
        guard canDownload else { return }
        operationTask?.cancel()
        let id = UUID()
        requestID = id
        availability = .downloading(progress: 0)
        lastError = nil
        operationTask = Task { [weak self, probeService] in
            do {
                guard let self else { return }
                let installer = try self.installerFactory()
                _ = try await installer.downloadPinnedHuggingFaceAndInstall { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        guard let self, self.requestID == id else { return }
                        let clamped = min(max(fraction, 0), 1)
                        if case .downloading(let previous) = self.availability {
                            let crossingCompilePhase = previous < 0.95 && clamped >= 0.95
                            guard crossingCompilePhase || abs(clamped - previous) >= 0.01 || clamped >= 1 else {
                                return
                            }
                        }
                        self.availability = .downloading(progress: clamped)
                    }
                }
                let resolution = try await probeService.resolve()
                guard self.requestID == id, !Task.isCancelled else { return }
                guard resolution.snapshot.source == .downloaded else {
                    throw AuraFaceComponentError.installationFailed
                }
                self.publish(resolution)
                KnownPeopleService.shared.reloadAfterStorageChange()
                // The reload itself no longer reads synchronously; load now so the deferred
                // embedding-space migration runs right after the verified install, as before.
                _ = KnownPeopleService.shared.loadDatabase()
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.requestID == id, !Task.isCancelled else { return }
                if let urlError = error as? URLError,
                   [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .timedOut]
                    .contains(urlError.code) {
                    self.availability = .offline
                    self.lastError = userInitiated ? error.localizedDescription : nil
                } else {
                    self.availability = .verificationFailed
                    self.lastError = error.localizedDescription
                }
            }
        }
    }

    func removeConfirmed() {
        guard canRemove else { return }
        userDefaults.set(true, forKey: UserDefaultsKeys.auraFaceUserRemoved)
        operationTask?.cancel()
        let id = UUID()
        requestID = id
        operationTask = Task { [weak self, probeService] in
            do {
                guard let self else { return }
                try await self.installerFactory().removeInstalledComponent()
                let resolution = try await probeService.resolve()
                guard self.requestID == id, !Task.isCancelled else { return }
                self.publish(resolution)
            } catch {
                guard let self, self.requestID == id, !Task.isCancelled else { return }
                self.lastError = error.localizedDescription
            }
        }
    }

    /// Test helper to await the active probe/download/remove task deterministically.
    func waitForCurrentOperation() async {
        await operationTask?.value
    }
}
