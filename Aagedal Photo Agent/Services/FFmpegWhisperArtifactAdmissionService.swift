import CryptoKit
import Darwin
import Foundation
import os
import Security

/// Session-only admission of exact files. Custom admission records identity, not trust;
/// bundled admission additionally requires independently supplied executable and model pins.
/// Callers retain access to the artifacts and obtain any required execution consent.
actor FFmpegWhisperArtifactAdmissionService {
    private nonisolated static let logger = Logger(subsystem: "com.aagedal.photo-agent", category: "WhisperAdmission")
    nonisolated static let maximumReceipts = 16
    nonisolated let filesystemQueue = DispatchSerialQueue(
        label: "com.aagedal.photo-agent.whisper-artifact-admission", qos: .utility
    )
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    nonisolated enum AdmissionError: LocalizedError, Equatable, Sendable {
        case invalidArtifact, unsafePath, artifactChanged, configurationMismatch, revoked, capacityExceeded, pinMismatch

        var errorDescription: String? {
            switch self {
            case .invalidArtifact, .unsafePath:
                return String(localized: "The transcription files couldn't be opened. Remove and download the model again in Settings → Transcription. If you chose custom files, check that they're compatible.")
            case .artifactChanged, .configurationMismatch:
                return String(localized: "The transcription files changed since transcription was turned on. Turn it on again in Settings → Transcription.")
            case .revoked:
                return String(localized: "Transcription was turned off. Turn it on again in Settings → Transcription.")
            case .capacityExceeded:
                return String(localized: "Transcription can't set up more files until the app restarts. Quit and reopen the app, then try again.")
            case .pinMismatch:
                return String(localized: "The transcription files don't match the expected download. Remove and download the model again in Settings → Transcription, or reinstall the app.")
            }
        }
    }

    nonisolated struct Receipt: Sendable {
        fileprivate let id: UUID
        let executable: FFmpegWhisperJobInput
        let model: FFmpegWhisperJobInput
        let vadModel: FFmpegWhisperJobInput?
        let buildIdentifier: String
        let modelIdentifier: String

        func configuration(language: String = "auto", useGPU: Bool = false,
                           timeoutSeconds: Double = 300, translate: Bool = false,
                           useVAD: Bool = true) -> FFmpegWhisperTranscriptionProvider.Configuration {
            .init(executable: executable, buildIdentifier: buildIdentifier, model: model,
                  modelIdentifier: modelIdentifier, vadModel: useVAD ? vadModel : nil,
                  language: language, useGPU: useGPU,
                  timeoutSeconds: timeoutSeconds, translate: translate)
        }
    }

    private struct Identity: Equatable, Sendable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let mode: UInt16
        let modifiedSeconds: Int
        let modifiedNanos: Int
        let changedSeconds: Int
        let changedNanos: Int
        init(_ info: stat) {
            device = info.st_dev; inode = info.st_ino; size = info.st_size; mode = info.st_mode
            modifiedSeconds = info.st_mtimespec.tv_sec; modifiedNanos = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec; changedNanos = info.st_ctimespec.tv_nsec
        }

        /// Whether both timestamps were safely in the past at `now`. On volumes with coarse
        /// timestamps (HFS+ 1 s, FAT/exFAT 2 s) a same-size rewrite within the same tick would
        /// keep every identity field, so an unsettled identity is re-hashed on revalidation.
        func isSettled(at now: Date) -> Bool {
            let modified = Date(timeIntervalSince1970: TimeInterval(modifiedSeconds) + TimeInterval(modifiedNanos) / 1e9)
            let changed = Date(timeIntervalSince1970: TimeInterval(changedSeconds) + TimeInterval(changedNanos) / 1e9)
            return now.timeIntervalSince(modified) >= 2.5 && now.timeIntervalSince(changed) >= 2.5
        }
    }
    private struct Entry: Sendable {
        let receipt: Receipt
        let executableIdentity: Identity
        let modelIdentity: Identity
        let vadModelIdentity: Identity?
        /// Admitted identities had settled when their digests were last verified, so an unchanged
        /// identity is sufficient evidence of unchanged bytes.
        var identitiesSettled: Bool
    }
    private var entries: [UUID: Entry] = [:]
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = Date.init) {
        self.now = now
    }

    private struct BundledRuntimeManifest: Decodable {
        let schemaVersion: Int
        let executableSHA256: String
        let executableByteCount: Int64
        let producerContract: String
        let vadModelFilename: String?
        let vadModelSHA256: String?
        let vadModelByteCount: Int64?
    }

    /// The app's resource seal authenticates the manifest generated after helper signing.
    /// Read pins only from that sealed resource, never derive an expected pin from the helper.
    func admitBundled(modelURL: URL, model: WhisperDownloadableModel, bundle: Bundle = .main) throws -> Receipt {
        try Task.checkCancellation()
        guard let resources = bundle.resourceURL else { throw AdmissionError.pinMismatch }
        let executableURL = resources.appendingPathComponent("ffmpeg", isDirectory: false)
        let manifestURL = resources.appendingPathComponent("whisper-runtime.json", isDirectory: false)
        let manifestCapture = try Self.capture(manifestURL, executable: false, maximumBytes: 16 * 1024)
        let manifestData = try Self.readManifest(manifestURL)
        guard manifestData.count == manifestCapture.0.byteCount,
              SHA256.hash(data: manifestData).map({ String(format: "%02x", $0) }).joined() == manifestCapture.0.sha256,
              let manifest = try? JSONDecoder().decode(BundledRuntimeManifest.self, from: manifestData),
              manifest.schemaVersion == 1, manifest.producerContract == "photo-agent-whisper-json-v1",
              manifest.executableByteCount > 0 else { throw AdmissionError.pinMismatch }
        let vadSpec: (url: URL, sha256: String, byteCount: Int64)?
        if manifest.vadModelFilename != nil || manifest.vadModelSHA256 != nil || manifest.vadModelByteCount != nil {
            guard let filename = manifest.vadModelFilename, !filename.isEmpty,
                  filename != ".", filename != "..", !filename.contains("/"), !filename.contains("\0"),
                  let vadSHA256 = manifest.vadModelSHA256,
                  let vadByteCount = manifest.vadModelByteCount, vadByteCount > 0 else {
                throw AdmissionError.pinMismatch
            }
            vadSpec = (resources.appendingPathComponent(filename, isDirectory: false), vadSHA256, vadByteCount)
        } else {
            vadSpec = nil
        }
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(bundle.bundleURL as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            Self.logger.error("Whisper admission failed: SecStaticCodeCreateWithPath returned \(createStatus, privacy: .private)")
            throw AdmissionError.pinMismatch
        }
        let validityStatus = SecStaticCodeCheckValidity(staticCode,
            SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate),
            nil)
        guard validityStatus == errSecSuccess else {
            Self.logger.error("Whisper admission failed: app bundle code signature check returned \(validityStatus, privacy: .private)")
            throw AdmissionError.pinMismatch
        }
        // Validate the same manifest identity after the signature check, so an intervening
        // resource replacement cannot substitute pins not covered by that successful check.
        let checkedManifest = try Self.capture(manifestURL, executable: false, maximumBytes: 16 * 1024)
        guard checkedManifest.0 == manifestCapture.0, checkedManifest.1 == manifestCapture.1 else {
            throw AdmissionError.artifactChanged
        }
        let receipt = try admitBundled(executableURL: executableURL, modelURL: modelURL,
            expectedExecutableSHA256: manifest.executableSHA256, expectedModelSHA256: model.sha256,
            expectedModelByteCount: model.byteCount, modelIdentifier: model.id,
            vadModelURL: vadSpec?.url, expectedVADModelSHA256: vadSpec?.sha256,
            expectedVADModelByteCount: vadSpec?.byteCount)
        guard receipt.executable.byteCount == manifest.executableByteCount else {
            revoke(receipt)
            throw AdmissionError.pinMismatch
        }
        return receipt
    }

    /// Does not execute either file or infer permission from a matching hash.
    func admitCustom(executableURL: URL, modelURL: URL) throws -> Receipt {
        try Task.checkCancellation()
        guard entries.count < Self.maximumReceipts else { throw AdmissionError.capacityExceeded }
        let executable = try Self.capture(executableURL, executable: true)
        let model = try Self.capture(modelURL, executable: false)
        guard executable.1.device != model.1.device || executable.1.inode != model.1.inode else {
            throw AdmissionError.invalidArtifact
        }
        return record(executable: executable, model: model, vadModel: nil,
                      buildIdentifier: "custom-unverified-sha256:" + executable.0.sha256,
                      modelIdentifier: "custom-unverified-sha256:" + model.0.sha256)
    }

    /// Pins must come from the bundled release manifest and the curated model catalog, never
    /// from hashing the candidate files at runtime. The executable pin covers the final signed
    /// binary: signing changes its bytes, so a pre-signing source digest is insufficient.
    func admitBundled(executableURL: URL, modelURL: URL, expectedExecutableSHA256: String,
                      expectedModelSHA256: String, expectedModelByteCount: Int64,
                      modelIdentifier: String,
                      vadModelURL: URL? = nil, expectedVADModelSHA256: String? = nil,
                      expectedVADModelByteCount: Int64? = nil) throws -> Receipt {
        try Task.checkCancellation()
        guard entries.count < Self.maximumReceipts else { throw AdmissionError.capacityExceeded }
        func isDigest(_ value: String) -> Bool {
            value.utf8.count == 64 && value.utf8.allSatisfy {
                (48...57).contains($0) || (97...102).contains($0)
            }
        }
        guard isDigest(expectedExecutableSHA256), isDigest(expectedModelSHA256),
              expectedModelByteCount > 0, !modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !modelIdentifier.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw AdmissionError.pinMismatch
        }
        let executable = try Self.capture(executableURL, executable: true)
        let model = try Self.capture(modelURL, executable: false)
        guard executable.0.sha256 == expectedExecutableSHA256,
              model.0.sha256 == expectedModelSHA256, model.0.byteCount == expectedModelByteCount,
              executable.1.device != model.1.device || executable.1.inode != model.1.inode else {
            let execMatch = executable.0.sha256 == expectedExecutableSHA256
            let modelMatch = model.0.sha256 == expectedModelSHA256
            let sizeMatch = model.0.byteCount == expectedModelByteCount
            Self.logger.error("Whisper admission failed: artifact pin mismatch (execMatch=\(execMatch, privacy: .private), modelMatch=\(modelMatch, privacy: .private), sizeMatch=\(sizeMatch, privacy: .private))")
            throw AdmissionError.pinMismatch
        }
        let vadModel: (FFmpegWhisperJobInput, Identity)?
        if vadModelURL != nil || expectedVADModelSHA256 != nil || expectedVADModelByteCount != nil {
            guard let vadModelURL, let expectedVADModelSHA256, let expectedVADModelByteCount,
                  isDigest(expectedVADModelSHA256), expectedVADModelByteCount > 0 else {
                throw AdmissionError.pinMismatch
            }
            let capturedVAD = try Self.capture(vadModelURL, executable: false, maximumBytes: 64 * 1024 * 1024)
            guard capturedVAD.0.sha256 == expectedVADModelSHA256,
                  capturedVAD.0.byteCount == expectedVADModelByteCount,
                  (capturedVAD.1.device != executable.1.device || capturedVAD.1.inode != executable.1.inode),
                  (capturedVAD.1.device != model.1.device || capturedVAD.1.inode != model.1.inode) else {
                throw AdmissionError.pinMismatch
            }
            vadModel = capturedVAD
        } else {
            vadModel = nil
        }
        return record(executable: executable, model: model, vadModel: vadModel,
                      buildIdentifier: "bundled-sha256:" + expectedExecutableSHA256,
                      modelIdentifier: modelIdentifier)
    }

    private func record(executable: (FFmpegWhisperJobInput, Identity),
                        model: (FFmpegWhisperJobInput, Identity),
                        vadModel: (FFmpegWhisperJobInput, Identity)?,
                        buildIdentifier: String,
                        modelIdentifier: String) -> Receipt {
        let receipt = Receipt(id: UUID(), executable: executable.0, model: model.0,
                              vadModel: vadModel?.0,
                              buildIdentifier: buildIdentifier, modelIdentifier: modelIdentifier)
        let verifiedAt = now()
        let vadSettled = vadModel.map { $0.1.isSettled(at: verifiedAt) } ?? true
        entries[receipt.id] = Entry(receipt: receipt, executableIdentity: executable.1,
                                    modelIdentity: model.1, vadModelIdentity: vadModel?.1,
                                    identitiesSettled: executable.1.isSettled(at: verifiedAt)
                                        && model.1.isSettled(at: verifiedAt) && vadSettled)
        return receipt
    }

    func revoke(_ receipt: Receipt) { entries.removeValue(forKey: receipt.id) }

    /// Checks both the pinned files and the provider metadata; the runner still snapshots and
    /// verifies exact bytes immediately before launch, closing the path-to-process substitution gap.
    ///
    /// The files were hashed when admitted. Revalidation (twice per memo: before and after
    /// inference) re-checks their full stat identity instead of re-reading a multi-GB model:
    /// the same link-free path walk and file checks as admission, and an identity (device,
    /// inode, size, mode, mtime, ctime; one link) equal to the one recorded with the verified
    /// digest. Any write, truncate, chmod or replacement changes that identity and ctime cannot
    /// be set back by user tools, so an unchanged identity means unchanged admitted bytes. A
    /// changed identity was already rejected before this change, hash or no hash. The bytes
    /// actually executed are independently verified against the pins by the job runner.
    func revalidate(_ receipt: Receipt,
                    configuration: FFmpegWhisperTranscriptionProvider.Configuration) throws {
        try Task.checkCancellation()
        guard let entry = entries[receipt.id] else { throw AdmissionError.revoked }
        guard configuration.executable == entry.receipt.executable,
              configuration.model == entry.receipt.model,
              configuration.vadModel == nil || configuration.vadModel == entry.receipt.vadModel,
              configuration.buildIdentifier == entry.receipt.buildIdentifier,
              configuration.modelIdentifier == entry.receipt.modelIdentifier else {
            throw AdmissionError.configurationMismatch
        }
        // Identities that had not settled when last verified are re-hashed, as before.
        let hashing = !entry.identitiesSettled
        let verifiedAt = now()
        let executable = try Self.capture(entry.receipt.executable.url, executable: true, hashing: hashing)
        let model = try Self.capture(entry.receipt.model.url, executable: false, hashing: hashing)
        guard executable.1 == entry.executableIdentity, model.1 == entry.modelIdentity,
              hashing ? (executable.0 == entry.receipt.executable && model.0 == entry.receipt.model)
                      : (executable.0.byteCount == entry.receipt.executable.byteCount
                         && model.0.byteCount == entry.receipt.model.byteCount) else {
            throw AdmissionError.artifactChanged
        }
        var vadSettled = true
        if let admittedVAD = entry.receipt.vadModel, let admittedVADIdentity = entry.vadModelIdentity {
            let vad = try Self.capture(admittedVAD.url, executable: false, maximumBytes: 64 * 1024 * 1024, hashing: hashing)
            guard vad.1 == admittedVADIdentity,
                  hashing ? (vad.0 == admittedVAD) : (vad.0.byteCount == admittedVAD.byteCount) else {
                throw AdmissionError.artifactChanged
            }
            vadSettled = vad.1.isSettled(at: verifiedAt)
        }
        if hashing, executable.1.isSettled(at: verifiedAt), model.1.isSettled(at: verifiedAt), vadSettled {
            entries[receipt.id]?.identitiesSettled = true
        }
    }

    nonisolated func authorizer(for receipt: Receipt) -> FFmpegWhisperTranscriptionProvider.AuthorizeArtifacts {
        { configuration in try await self.revalidate(receipt, configuration: configuration) }
    }

    private static func readManifest(_ url: URL) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw AdmissionError.unsafePath }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= 16 * 1024 else { throw AdmissionError.invalidArtifact }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024 + 1)
        while data.count <= 16 * 1024 {
            try Task.checkCancellation()
            let count = Darwin.read(descriptor, &buffer, buffer.count - data.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw AdmissionError.invalidArtifact }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard data.count <= 16 * 1024 else { throw AdmissionError.invalidArtifact }
        return data
    }

    /// Opens `url` without following any link and validates it. With `hashing`, streams the
    /// bytes through SHA-256; without, returns an empty digest and only the verified identity.
    private static func capture(_ url: URL, executable: Bool, maximumBytes: Int64? = nil,
                                hashing: Bool = true) throws -> (FFmpegWhisperJobInput, Identity) {
        try Task.checkCancellation()
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              url.path.hasPrefix("/"), !url.path.utf8.contains(0) else { throw AdmissionError.unsafePath }
        let parts = url.path.split(separator: "/")
        guard !parts.isEmpty, !parts.contains("."), !parts.contains("..") else {
            throw AdmissionError.unsafePath
        }
        var directory = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw AdmissionError.unsafePath }
        defer { close(directory) }
        for part in parts.dropLast() {
            let next = openat(directory, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw AdmissionError.unsafePath }
            close(directory); directory = next
        }
        let descriptor = openat(directory, String(parts.last!), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw AdmissionError.unsafePath }
        defer { close(descriptor) }
        var before = stat()
        let maximum: Int64 = maximumBytes ?? (executable ? 512 * 1024 * 1024 : Int64(4) * 1024 * 1024 * 1024)
        guard fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_nlink == 1, before.st_size > 0, before.st_size <= maximum,
              !executable || before.st_mode & 0o111 != 0,
              before.st_mode & (S_ISUID | S_ISGID) == 0 else { throw AdmissionError.invalidArtifact }
        var hash = SHA256()
        var total: Int64 = 0
        if hashing {
            FFmpegWhisperHashObserver.current?(url)
            let buffer = UnsafeMutableRawBufferPointer.allocate(
                byteCount: FFmpegWhisperHashObserver.bufferSize, alignment: 16)
            defer { buffer.deallocate() }
            while true {
                try Task.checkCancellation()
                let count = Darwin.read(descriptor, buffer.baseAddress, min(buffer.count, Int(before.st_size - total + 1)))
                if count < 0, errno == EINTR { continue }
                guard count >= 0 else { throw AdmissionError.invalidArtifact }
                if count == 0 { break }
                total += Int64(count)
                guard total <= before.st_size else { throw AdmissionError.artifactChanged }
                hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[0..<count]))
            }
        } else {
            total = Int64(before.st_size)
        }
        var after = stat()
        var pathInfo = stat()
        guard fstat(descriptor, &after) == 0, total == before.st_size,
              Identity(before) == Identity(after), after.st_nlink == 1,
              fstatat(directory, String(parts.last!), &pathInfo, AT_SYMLINK_NOFOLLOW) == 0,
              Identity(after) == Identity(pathInfo) else { throw AdmissionError.artifactChanged }
        return (.init(url: url, byteCount: total,
                      sha256: hashing ? hash.finalize().map { String(format: "%02x", $0) }.joined() : ""),
                Identity(after))
    }
}
