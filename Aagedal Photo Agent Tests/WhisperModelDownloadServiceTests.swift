import CryptoKit
import Darwin
import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Managed Whisper model downloads")
struct WhisperModelDownloadServiceTests {
    private let bytes = Data("ggml model fixture".utf8)

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let canonical = try #require(realpath(root.path, nil))
        defer { free(canonical) }
        return URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
    }

    private func model() -> WhisperDownloadableModel {
        WhisperDownloadableModel(id: "fixture", title: "Fixture", byteCount: Int64(bytes.count),
            sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
            url: URL(string: "https://example.com/immutable-model.bin")!)
    }

    @Test("Local inventory includes corrupt regular weights without hashing or downloading")
    func localInventory() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("ggml-fixture.bin")
        try Data([0]).write(to: target)
        try bytes.write(to: root.appendingPathComponent("unrelated.bin"))
        let service = WhisperModelDownloadService(directory: root, fetch: { _, _, _ in
            Issue.record("Inventory must never download")
        }, verificationCheckpoint: { Issue.record("Inventory must never hash weights") })
        #expect(try await service.localModelIDs(models: [model()]) == ["fixture"])
        try await service.remove(model())
        #expect(try await service.localModelIDs(models: [model()]).isEmpty)
        #expect(try Data(contentsOf: root.appendingPathComponent("unrelated.bin")) == bytes)
    }

    @Test("Local inventory does not advertise linked weights", arguments: [false, true])
    func linkedInventory(hardlink: Bool) async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let external = root.appendingPathComponent("external.bin")
        let target = root.appendingPathComponent("ggml-fixture.bin")
        try bytes.write(to: external)
        if hardlink { try FileManager.default.linkItem(at: external, to: target) }
        else { try FileManager.default.createSymbolicLink(at: target, withDestinationURL: external) }
        #expect(try await WhisperModelDownloadService(directory: root).localModelIDs(models: [model()]).isEmpty)
        #expect(try Data(contentsOf: external) == bytes)
    }

    @Test("Absent inventory stays read-only and linked cache roots refuse")
    func absentOrLinkedInventory() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent("cache")
        #expect(try await WhisperModelDownloadService(directory: cache).localModelIDs().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: cache.path))
        try FileManager.default.createSymbolicLink(at: cache, withDestinationURL: root)
        await #expect(throws: WhisperModelDownloadService.DownloadError.unsafeStorage) {
            try await WhisperModelDownloadService(directory: cache).localModelIDs()
        }
    }

    @Test("Catalog pins multilingual weights to immutable revisions and exact identities")
    func catalog() {
        #expect(WhisperDownloadableModel.catalog.map(\.id) == ["tiny", "base", "small", "large-v3-turbo", "large-v3", "nb-tiny", "nb-small", "nb-medium", "nb-large"])
        #expect(WhisperDownloadableModel.catalog.map(\.byteCount) == [77_691_713, 147_951_465, 487_601_967, 1_624_555_275, 3_095_033_483,
            77_691_730, 487_601_984, 1_533_763_076, 3_095_033_483])
        for model in WhisperDownloadableModel.catalog {
            let revision = model.url.pathComponents.dropLast().last ?? ""
            #expect(revision.count == 40)
            #expect(revision.allSatisfy { $0.isHexDigit })
            #expect(model.url.host == "huggingface.co")
            #expect(model.sha256.count == 64)
            if model.id.hasPrefix("nb-") {
                #expect(model.url.path.hasPrefix("/NbAiLab/nb-whisper-"))
                #expect(model.url.lastPathComponent == "ggml-model.bin")
            } else {
                #expect(revision == WhisperDownloadableModel.revision)
            }
        }
    }

    @Test("Verified download publishes a private model and reuse avoids network")
    func downloadAndReuse() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = bytes
        let service = WhisperModelDownloadService(directory: root, fetch: { _, destination, progress in
            try bytes.write(to: destination)
            progress(0.5)
        })
        #expect(try await service.installedURL(for: model()) == nil)
        let result = try await service.download(model())
        let canonical = try #require(realpath(result.path, nil))
        defer { free(canonical) }
        #expect(result.path == String(cString: canonical))
        #expect(try Data(contentsOf: result) == bytes)
        let attributes = try FileManager.default.attributesOfItem(atPath: result.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let reuse = WhisperModelDownloadService(directory: root, fetch: { _, _, _ in
            throw URLError(.notConnectedToInternet)
        })
        #expect(try await reuse.download(model()) == result)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["ggml-fixture.bin"])
        try await reuse.remove(model())
        #expect(try await reuse.installedURL(for: model()) == nil)
    }

    @Test("GGUF filenames share verification and cannot escape the storage folder")
    func ggufFileName() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = bytes
        let service = WhisperModelDownloadService(directory: root, fetch: { _, destination, _ in
            try bytes.write(to: destination)
        })
        var artifact = model()
        artifact.fileName = "gemma-4-12b-it-Q4_K_M.gguf"
        let result = try await service.download(artifact)
        #expect(result.lastPathComponent == artifact.fileName)
        #expect(try Data(contentsOf: result) == bytes)
        artifact.fileName = "../escape.gguf"
        do {
            _ = try await service.download(artifact)
            Issue.record("An unsafe filename was admitted")
        } catch { #expect(error as? WhisperModelDownloadService.DownloadError == .invalidModel) }
    }

    @Test("Description models use distinct verified files and switch without redownloading")
    func descriptionModelCatalog() async throws {
        let catalog = DescriptionAssistantDownloadModel.allCases
        #expect(catalog.count == 5)
        #expect(DescriptionAssistantDownloadModel.recommended == .gemma4_12B)
        #expect(Set(catalog.map { $0.artifact.id }).count == catalog.count)
        #expect(Set(catalog.map { $0.artifact.fileName }).count == catalog.count)
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = bytes
        let service = WhisperModelDownloadService(directory: root, fetch: { _, destination, _ in
            try bytes.write(to: destination)
        })
        let offline = WhisperModelDownloadService(directory: root, fetch: { _, _, _ in
            throw URLError(.notConnectedToInternet)
        })
        let descriptionDownloads = WhisperModelDownloadService(directory: root,
            maximumModelByteCount: DescriptionAssistantDownloadModel.maximumDownloadByteCount)
        for option in catalog {
            let pinned = option.artifact
            #expect(pinned.byteCount > 4_000_000_000 && pinned.byteCount < 18_000_000_000)
            #expect(try await descriptionDownloads.installedURL(for: pinned) == nil)
            #expect(pinned.sha256.count == 64 && pinned.sha256.allSatisfy { $0.isHexDigit })
            #expect(pinned.url.pathComponents.dropLast().last?.count == 40)
            #expect(pinned.url.lastPathComponent == pinned.fileName)
            let fixture = WhisperDownloadableModel(id: pinned.id, title: pinned.title,
                byteCount: Int64(bytes.count),
                sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
                url: pinned.url, fileName: pinned.fileName)
            let downloaded = try await service.download(fixture)
            #expect(downloaded.lastPathComponent == pinned.fileName)
            #expect(try await offline.download(fixture) == downloaded)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == catalog.count)
    }

    @Test("Description download size allowance does not widen the Whisper default")
    func descriptionDownloadSizeLimit() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let whisper = WhisperModelDownloadService(directory: root)
        let largeModel = DescriptionAssistantDownloadModel.inkling2Mini.artifact
        do {
            _ = try await whisper.installedURL(for: largeModel)
            Issue.record("Whisper must retain its 4 GB limit")
        } catch { #expect(error as? WhisperModelDownloadService.DownloadError == .invalidModel) }
        let description = WhisperModelDownloadService(directory: root,
            maximumModelByteCount: DescriptionAssistantDownloadModel.maximumDownloadByteCount)
        let oversized = WhisperDownloadableModel(id: largeModel.id, title: largeModel.title,
            byteCount: DescriptionAssistantDownloadModel.maximumDownloadByteCount + 1,
            sha256: largeModel.sha256, url: largeModel.url, fileName: largeModel.fileName)
        do {
            _ = try await description.installedURL(for: oversized)
            Issue.record("Description downloads must retain a bounded size limit")
        } catch { #expect(error as? WhisperModelDownloadService.DownloadError == .invalidModel) }
    }

    @Test("WhisperModelDiscovery finds and SHA-256 verifies models shared by sibling apps and Hugging Face symlinks")
    func whisperSharedAppDiscovery() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }

        let standardData = Data("standard-whisper-weights-0001".utf8)
        let norwegianData = Data("norwegian-whisper-weight-0002".utf8)
        #expect(standardData.count == norwegianData.count)
        let standardModel = WhisperDownloadableModel(
            id: "large-v3",
            title: "Large v3",
            byteCount: Int64(standardData.count),
            sha256: SHA256.hash(data: standardData).map { String(format: "%02x", $0) }.joined(),
            url: URL(string: "https://example.com/ggml-large-v3.bin")!
        )
        let norwegianModel = WhisperDownloadableModel(
            id: "nb-large",
            title: "Norwegian Large",
            byteCount: Int64(norwegianData.count),
            sha256: SHA256.hash(data: norwegianData).map { String(format: "%02x", $0) }.joined(),
            url: URL(string: "https://example.com/nb-large.bin")!
        )

        let mediaConverterDir = root.appendingPathComponent("Library/Application Support/AagedalMediaConverter/whisper-models", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaConverterDir, withIntermediateDirectories: true)
        let mcFile = mediaConverterDir.appendingPathComponent("ggml-large-v3.bin")
        try standardData.write(to: mcFile)

        // Hugging Face cache with symlink snapshot -> blob for the same-sized Norwegian model.
        let hfBlobDir = root.appendingPathComponent(".cache/huggingface/hub/models--NbAiLab--nb-whisper-large/blobs", isDirectory: true)
        let hfSnapDir = root.appendingPathComponent(".cache/huggingface/hub/models--NbAiLab--nb-whisper-large/snapshots/rev1", isDirectory: true)
        try FileManager.default.createDirectory(at: hfBlobDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hfSnapDir, withIntermediateDirectories: true)
        let hfBlob = hfBlobDir.appendingPathComponent("blob123")
        try norwegianData.write(to: hfBlob)
        let hfLink = hfSnapDir.appendingPathComponent("ggml-model.bin")
        try FileManager.default.createSymbolicLink(at: hfLink, withDestinationURL: hfBlob)

        let locations = WhisperModelDiscovery.locations(home: root, environment: [:])
        let sources = WhisperModelDiscovery.discoverCandidateSources(
            models: [standardModel, norwegianModel],
            locations: locations
        )
        #expect(sources["large-v3"] == "Aagedal Media Converter")
        #expect(sources["nb-large"] == "Hugging Face")

        let foundStandard = try WhisperModelDiscovery.existingModel(for: standardModel, locations: locations)
        #expect(foundStandard?.source == "Aagedal Media Converter")
        #expect(foundStandard?.url.lastPathComponent == "ggml-large-v3.bin")

        let foundNorwegian = try WhisperModelDiscovery.existingModel(for: norwegianModel, locations: locations)
        #expect(foundNorwegian?.source == "Hugging Face")
        // Must resolve symlink to physical realpath (/private/var/...) for O_NOFOLLOW admission compatibility.
        let expectedPhysicalBlob = try #require(realpath(hfBlob.path, nil))
        defer { free(expectedPhysicalBlob) }
        #expect(foundNorwegian?.url.path == String(cString: expectedPhysicalBlob))
    }

    @Test("Corrupt and truncated downloads never publish and partial files are removed", arguments: [false, true])
    func invalidDownload(truncated: Bool) async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let count = bytes.count
        let service = WhisperModelDownloadService(directory: root, fetch: { _, destination, _ in
            try Data(repeating: 0, count: truncated ? count - 1 : count).write(to: destination)
        })
        let error: WhisperModelDownloadService.DownloadError = truncated ? .sizeMismatch : .checksumMismatch
        await #expect(throws: error) { _ = try await service.download(model()) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test("Removal is idempotent when the cache or model has already disappeared")
    func removeMissingCache() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = root.appendingPathComponent("missing/models")
        let service = WhisperModelDownloadService(directory: storage)
        try await service.remove(model())
        #expect(!FileManager.default.fileExists(atPath: storage.path))
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try await service.remove(model())
        #expect(try FileManager.default.contentsOfDirectory(atPath: storage.path).isEmpty)
    }

    @Test("Cancelled removal preserves installed bytes and a subsequent removal succeeds")
    func cancelledRemoval() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("ggml-fixture.bin")
        try bytes.write(to: target)
        let service = WhisperModelDownloadService(directory: root)
        let selected = model()
        let removal = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await service.remove(selected)
        }
        await #expect(throws: CancellationError.self) { try await removal.value }
        #expect(try Data(contentsOf: target) == bytes)
        try await service.remove(selected)
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    @Test("Removal refuses linked ancestors even when the model cache is missing")
    func removalLinkedParent() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let external = root.appendingPathComponent("external")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: false)
        let linked = root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: external)
        let service = WhisperModelDownloadService(directory: linked.appendingPathComponent("missing/models"))
        await #expect(throws: WhisperModelDownloadService.DownloadError.unsafeStorage) {
            try await service.remove(model())
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: external.path).isEmpty)
    }

    @Test("Removal never recursively deletes a directory occupying the model path")
    func removalDirectoryLeaf() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("ggml-fixture.bin")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let child = target.appendingPathComponent("unrelated")
        try bytes.write(to: child)
        let service = WhisperModelDownloadService(directory: root)
        await #expect(throws: (any Error).self) { try await service.remove(model()) }
        #expect(try Data(contentsOf: child) == bytes)
    }

    @Test("Failed replacement preserves the existing file")
    func preserveExisting() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("ggml-fixture.bin")
        let old = Data("previous model".utf8)
        try old.write(to: target)
        let service = WhisperModelDownloadService(directory: root, fetch: { _, destination, _ in
            try Data("bad".utf8).write(to: destination)
        })
        await #expect(throws: WhisperModelDownloadService.DownloadError.sizeMismatch) {
            _ = try await service.download(model())
        }
        #expect(try Data(contentsOf: target) == old)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["ggml-fixture.bin"])
    }

    @Test("Cancellation after transfer cleans partial output and allows retry")
    func cancellation() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = bytes
        let service = WhisperModelDownloadService(directory: root, fetch: { _, destination, _ in
            try bytes.write(to: destination)
            withUnsafeCurrentTask { $0?.cancel() }
        })
        let model = model()
        let download = Task { try await service.download(model) }
        await #expect(throws: CancellationError.self) { _ = try await download.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        let retry = WhisperModelDownloadService(directory: root, fetch: { _, destination, _ in try bytes.write(to: destination) })
        #expect(try await retry.download(model).lastPathComponent == "ggml-fixture.bin")
    }

    @Test("Changed installed model is rejected")
    func installedMutation() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = bytes
        let service = WhisperModelDownloadService(directory: root, fetch: { _, destination, _ in try bytes.write(to: destination) })
        let installed = try await service.download(model())
        try Data(repeating: 0, count: bytes.count).write(to: installed)
        await #expect(throws: WhisperModelDownloadService.DownloadError.checksumMismatch) {
            _ = try await service.installedURL(for: model())
        }
    }

    @Test("Symlinks and hardlinks cannot masquerade as installed models", arguments: [false, true])
    func unsafeLeaf(hardlink: Bool) async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let external = root.appendingPathComponent("external")
        let target = root.appendingPathComponent("ggml-fixture.bin")
        try bytes.write(to: external)
        if hardlink { try FileManager.default.linkItem(at: external, to: target) }
        else { try FileManager.default.createSymbolicLink(at: target, withDestinationURL: external) }
        let service = WhisperModelDownloadService(directory: root)
        await #expect(throws: WhisperModelDownloadService.DownloadError.unsafeStorage) {
            _ = try await service.installedURL(for: model())
        }
        try await service.remove(model())
        #expect(try Data(contentsOf: external) == bytes)
    }

    @Test("Dangling links refuse download before fetching")
    func danglingInstalledLink() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = root.appendingPathComponent("missing")
        let target = root.appendingPathComponent("ggml-fixture.bin")
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: missing)
        let service = WhisperModelDownloadService(directory: root, fetch: { _, _, _ in
            Issue.record("Unsafe cached entry must be refused before fetching")
        })
        await #expect(throws: WhisperModelDownloadService.DownloadError.unsafeStorage) {
            _ = try await service.installedURL(for: model())
        }
        await #expect(throws: WhisperModelDownloadService.DownloadError.unsafeStorage) {
            _ = try await service.download(model())
        }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: target.path) == missing.path)
    }

    @Test("Linked parent is refused before creating model storage")
    func linkedParent() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let external = root.appendingPathComponent("external")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: false)
        let linked = root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: external)
        let service = WhisperModelDownloadService(directory: linked.appendingPathComponent("models"))
        await #expect(throws: WhisperModelDownloadService.DownloadError.unsafeStorage) {
            _ = try await service.download(model())
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: external.path).isEmpty)
    }

    @Test("Linked transfer output is refused without changing its source", arguments: [false, true])
    func linkedTransferOutput(hardlink: Bool) async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let external = root.appendingPathComponent("external")
        try bytes.write(to: external)
        #expect(chmod(external.path, 0o640) == 0)
        let service = WhisperModelDownloadService(directory: root, fetch: { _, destination, _ in
            if hardlink { try FileManager.default.linkItem(at: external, to: destination) }
            else { try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: external) }
        })
        await #expect(throws: WhisperModelDownloadService.DownloadError.unsafeStorage) {
            _ = try await service.download(model())
        }
        #expect(try Data(contentsOf: external) == bytes)
        let attributes = try FileManager.default.attributesOfItem(atPath: external.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o640)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["external"])
    }

    @Test("A model appearing during transfer is preserved")
    func targetAppearsDuringTransfer() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = bytes
        let target = root.appendingPathComponent("ggml-fixture.bin")
        let service = WhisperModelDownloadService(directory: root, fetch: { _, destination, _ in
            try bytes.write(to: destination)
            try bytes.write(to: target)
        })
        await #expect(throws: WhisperModelDownloadService.DownloadError.storageChanged) {
            _ = try await service.download(model())
        }
        #expect(try Data(contentsOf: target) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["ggml-fixture.bin"])
        #expect(try await service.installedURL(for: model()) == target)
    }

    @Test("Storage replacement refuses publication and cleans only the original partial")
    func replacedDirectory() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = root.appendingPathComponent("models")
        let moved = root.appendingPathComponent("moved")
        let bytes = bytes
        let service = WhisperModelDownloadService(directory: storage, fetch: { _, destination, _ in
            try bytes.write(to: destination)
            try FileManager.default.moveItem(at: storage, to: moved)
            try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            // A replacement root's coincidentally named partial belongs to someone else.
            try bytes.write(to: destination)
        })
        await #expect(throws: WhisperModelDownloadService.DownloadError.storageChanged) {
            _ = try await service.download(model())
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: moved.path).isEmpty)
        let remaining = try FileManager.default.contentsOfDirectory(at: storage, includingPropertiesForKeys: nil)
        #expect(remaining.count == 1)
        #expect(remaining.first?.pathExtension == "partial")
        if let partial = remaining.first { #expect(try Data(contentsOf: partial) == bytes) }
    }

    private actor RetryTransfer {
        var attempts = 0
        func shouldFail() -> Bool {
            attempts += 1
            return attempts == 1
        }
    }

    @Test("Interrupted transfer preserves the old file and the same service can retry")
    func interruptedTransferRetry() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("ggml-fixture.bin")
        let old = Data("old incomplete model".utf8)
        try old.write(to: target)
        let bytes = bytes
        let transfer = RetryTransfer()
        let service = WhisperModelDownloadService(directory: root, fetch: { _, destination, _ in
            try bytes.write(to: destination)
            if await transfer.shouldFail() { throw URLError(.networkConnectionLost) }
        })
        await #expect(throws: URLError.self) { _ = try await service.download(model()) }
        #expect(try Data(contentsOf: target) == old)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["ggml-fixture.bin"])
        #expect(try await service.download(model()) == target)
        #expect(try Data(contentsOf: target) == bytes)
    }

    private actor TransferGate {
        var started = false
        private var continuation: CheckedContinuation<Void, Never>?
        func pause() async {
            started = true
            await withCheckedContinuation { continuation = $0 }
        }
        func resume() { continuation?.resume(); continuation = nil }
    }

    @Test("Concurrent download and removal are refused while a transfer is active")
    func busy() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = bytes
        let gate = TransferGate()
        let service = WhisperModelDownloadService(directory: root, fetch: { _, destination, _ in
            await gate.pause()
            try bytes.write(to: destination)
        })
        let model = model()
        let first = Task { try await service.download(model) }
        while !(await gate.started) { await Task.yield() }
        await #expect(throws: WhisperModelDownloadService.DownloadError.busy) {
            _ = try await service.download(model)
        }
        await #expect(throws: WhisperModelDownloadService.DownloadError.busy) {
            try await service.remove(model)
        }
        await gate.resume()
        _ = try await first.value
    }

    @Test("Transfer cleanup refuses active transfers across service instances")
    func transferCleanupBusy() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = bytes
        let gate = TransferGate()
        let service = WhisperModelDownloadService(directory: root, fetch: { model, destination, _ in
            #expect(destination.lastPathComponent.hasPrefix(".\(model.id)."))
            try bytes.write(to: destination)
            await gate.pause()
        })
        let model = model()
        let transfer = Task { try await service.download(model) }
        while !(await gate.started) { await Task.yield() }
        await #expect(throws: WhisperModelDownloadService.DownloadError.busy) {
            try await service.cleanUpInterruptedTransfers(modelID: model.id) { try $0() }
        }
        let secondService = WhisperModelDownloadService(directory: root)
        await #expect(throws: WhisperModelDownloadService.DownloadError.busy) {
            try await secondService.cleanUpInterruptedTransfers(modelID: model.id) { try $0() }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 1)
        await gate.resume()
        _ = try await transfer.value
        #expect(try await secondService.cleanUpInterruptedTransfers(modelID: model.id) { try $0() } == 0)
    }

    @Test("Transfer cleanup preflights every candidate before deleting", arguments: [false, true])
    func transferCleanupUnsafeCandidate(hardlink: Bool) async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let regular = root.appendingPathComponent(".fixture.\(UUID().uuidString).partial")
        try bytes.write(to: regular)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: regular.path)
        let source = root.appendingPathComponent("external")
        try bytes.write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source.path)
        let unsafe = root.appendingPathComponent(".fixture.\(UUID().uuidString).partial")
        if hardlink { try FileManager.default.linkItem(at: source, to: unsafe) }
        else { try FileManager.default.createSymbolicLink(at: unsafe, withDestinationURL: source) }
        let service = WhisperModelDownloadService(directory: root)
        await #expect(throws: WhisperModelDownloadService.DownloadError.unsafeStorage) {
            try await service.cleanUpInterruptedTransfers(modelID: "fixture") { try $0() }
        }
        #expect(try Data(contentsOf: regular) == bytes)
        #expect(try Data(contentsOf: source) == bytes)
    }

    @Test("Transfer cleanup bounds the full sweep before mutation")
    func transferCleanupBounds() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var partials: [URL] = []
        for _ in 0..<65 {
            let partial = root.appendingPathComponent(".fixture.\(UUID().uuidString).partial")
            try bytes.write(to: partial)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: partial.path)
            partials.append(partial)
        }
        let service = WhisperModelDownloadService(directory: root)
        await #expect(throws: WhisperModelDownloadService.DownloadError.cleanupLimitExceeded) {
            try await service.cleanUpInterruptedTransfers(modelID: "fixture") { try $0() }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 65)
        try FileManager.default.removeItem(at: partials[0])
        #expect(try await service.cleanUpInterruptedTransfers(modelID: "fixture") { try $0() } == 64)
    }

    @Test("Transfer cleanup refuses a redirected cache after authorization suspension")
    func transferCleanupDirectoryRace() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        let partial = cache.appendingPathComponent(".fixture.\(UUID().uuidString).partial")
        try bytes.write(to: partial)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: partial.path)
        let moved = root.appendingPathComponent("moved")
        let service = WhisperModelDownloadService(directory: cache)
        await #expect(throws: WhisperModelDownloadService.DownloadError.unsafeStorage) {
            try await service.cleanUpInterruptedTransfers(modelID: "fixture") { operation in
                try FileManager.default.moveItem(at: cache, to: moved)
                try FileManager.default.createSymbolicLink(at: cache, withDestinationURL: moved)
                return try operation()
            }
        }
        #expect(try Data(contentsOf: moved.appendingPathComponent(partial.lastPathComponent)) == bytes)
    }

    @Test("Installed lookup refuses linked ancestors even when the model is absent")
    func installedLookupLinkedParent() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let external = root.appendingPathComponent("external")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: false)
        let linked = root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: external)
        let service = WhisperModelDownloadService(directory: linked.appendingPathComponent("missing/models"))
        await #expect(throws: WhisperModelDownloadService.DownloadError.unsafeStorage) {
            _ = try await service.installedURL(for: model())
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: external.path).isEmpty)
    }

    @Test("Cancelled installed lookup cannot report either availability or absence", arguments: [false, true])
    func cancelledInstalledLookup(present: Bool) async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        if present { try bytes.write(to: root.appendingPathComponent("ggml-fixture.bin")) }
        let service = WhisperModelDownloadService(directory: root)
        let selected = model()
        let lookup = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.installedURL(for: selected)
        }
        await #expect(throws: CancellationError.self) { _ = try await lookup.value }
    }

    @Test("Installed verification rejects a directory replaced while hashing", arguments: [false, true])
    func installedDirectoryReplacement(reuse: Bool) async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = root.appendingPathComponent("models")
        let moved = root.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try bytes.write(to: storage.appendingPathComponent("ggml-fixture.bin"))
        let service = WhisperModelDownloadService(directory: storage, fetch: { _, _, _ in
            Issue.record("A changed cache must not trigger a replacement transfer")
        }, verificationCheckpoint: {
            try FileManager.default.moveItem(at: storage, to: moved)
            try FileManager.default.createSymbolicLink(at: storage, withDestinationURL: moved)
        })
        await #expect(throws: WhisperModelDownloadService.DownloadError.storageChanged) {
            if reuse { _ = try await service.download(model()) }
            else { _ = try await service.installedURL(for: model()) }
        }
        #expect(try Data(contentsOf: moved.appendingPathComponent("ggml-fixture.bin")) == bytes)
    }

    @Test("Installed verification rechecks ancestors after descriptor-bound hashing")
    func installedAncestorReplacement() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appendingPathComponent("parent")
        let moved = root.appendingPathComponent("moved")
        let storage = parent.appendingPathComponent("models")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try bytes.write(to: storage.appendingPathComponent("ggml-fixture.bin"))
        let service = WhisperModelDownloadService(directory: storage, verificationCheckpoint: {
            try FileManager.default.moveItem(at: parent, to: moved)
            try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: moved)
        })
        await #expect(throws: WhisperModelDownloadService.DownloadError.unsafeStorage) {
            _ = try await service.installedURL(for: model())
        }
        #expect(try Data(contentsOf: moved.appendingPathComponent("models/ggml-fixture.bin")) == bytes)
    }

    @Test("Publication rejects ancestors redirected during partial verification")
    func publicationAncestorReplacement() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appendingPathComponent("parent")
        let moved = root.appendingPathComponent("moved")
        let storage = parent.appendingPathComponent("models")
        let bytes = bytes
        let service = WhisperModelDownloadService(directory: storage, fetch: { _, destination, _ in
            try bytes.write(to: destination)
        }, verificationCheckpoint: {
            try FileManager.default.moveItem(at: parent, to: moved)
            try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: moved)
        })
        await #expect(throws: WhisperModelDownloadService.DownloadError.unsafeStorage) {
            _ = try await service.download(model())
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: moved.appendingPathComponent("models").path).isEmpty)
    }

    @Test("Writable installed models are refused before reuse", arguments: [0o620, 0o602, 0o666])
    func writableInstalledModel(permissions: Int) async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("ggml-fixture.bin")
        try bytes.write(to: target)
        #expect(chmod(target.path, mode_t(permissions)) == 0)
        let service = WhisperModelDownloadService(directory: root, fetch: { _, _, _ in
            Issue.record("Unsafe permissions must be refused before fetching")
        })
        await #expect(throws: WhisperModelDownloadService.DownloadError.unsafeStorage) {
            _ = try await service.installedURL(for: model())
        }
        await #expect(throws: WhisperModelDownloadService.DownloadError.unsafeStorage) {
            _ = try await service.download(model())
        }
        #expect(try Data(contentsOf: target) == bytes)
    }

    @Test("Production staging writes only to its retained directory after path replacement")
    func stagingRetainsDirectory() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = root.appendingPathComponent("models")
        let moved = root.appendingPathComponent("moved")
        let source = root.appendingPathComponent("network-download")
        try bytes.write(to: source)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false)
        let descriptor = open(storage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        #expect(descriptor >= 0)
        defer { close(descriptor) }
        try FileManager.default.moveItem(at: storage, to: moved)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false)
        try WhisperDownloadedFileStaging.copy(source, to: "test.partial", in: descriptor, byteCount: Int64(bytes.count))
        #expect(try FileManager.default.contentsOfDirectory(atPath: storage.path).isEmpty)
        #expect(try Data(contentsOf: moved.appendingPathComponent("test.partial")) == bytes)
    }

    @Test("Production staging refuses existing output and linked source", arguments: [false, true])
    func stagingRejectsUnsafeFiles(linkedSource: Bool) throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let external = root.appendingPathComponent("external")
        let target = root.appendingPathComponent("test.partial")
        try bytes.write(to: external)
        if linkedSource {
            try FileManager.default.createSymbolicLink(at: source, withDestinationURL: external)
        } else {
            try bytes.write(to: source)
            try FileManager.default.createSymbolicLink(at: target, withDestinationURL: external)
        }
        let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        #expect(descriptor >= 0)
        defer { close(descriptor) }
        #expect(throws: WhisperModelDownloadService.DownloadError.unsafeStorage) {
            try WhisperDownloadedFileStaging.copy(source, to: "test.partial", in: descriptor, byteCount: Int64(bytes.count))
        }
        #expect(try Data(contentsOf: external) == bytes)
        if !linkedSource {
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: target.path) == external.path)
        }
    }

    @Test("Cancellation during production staging removes only its partial")
    func stagingCancellation() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        try bytes.write(to: source)
        let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        #expect(descriptor >= 0)
        defer { close(descriptor) }
        var checks = 0
        #expect(throws: CancellationError.self) {
            try WhisperDownloadedFileStaging.copy(source, to: "test.partial", in: descriptor, byteCount: Int64(bytes.count),
                checkCancellation: {
                    checks += 1
                    if checks == 2 { throw CancellationError() }
                })
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["source"])
    }

    @Test("Path traversal model IDs are rejected before fetching")
    func unsafeID() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let good = model()
        let invalid = WhisperDownloadableModel(id: "../../escape", title: good.title, byteCount: good.byteCount, sha256: good.sha256, url: good.url)
        await #expect(throws: WhisperModelDownloadService.DownloadError.invalidModel) {
            _ = try await WhisperModelDownloadService(directory: root).download(invalid)
        }
    }
}
