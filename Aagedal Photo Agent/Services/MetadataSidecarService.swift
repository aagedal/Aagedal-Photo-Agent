import Foundation
import os

private nonisolated let sidecarLogger = Logger(subsystem: "com.aagedal.photo-agent", category: "MetadataSidecarService")

/// Process-wide record of app-sidecar mutations, so a reader that took a directory listing
/// can tell which photos' carriers may have changed after it. Keyed by filename (case and
/// Unicode normalization folded): a collision across folders only over-reports, which costs
/// the reader one fresh read and never hides a write. Writers note *after* touching disk, so
/// a listing taken before the note is always flagged.
nonisolated final class MetadataSidecarWriteJournal: @unchecked Sendable {
    static let shared = MetadataSidecarWriteJournal()

    private let lock = NSLock()
    private var generationValue: UInt64 = 0
    private var lastWriteByName: [String: UInt64] = [:]
    private var lastWildcardWrite: UInt64 = 0

    /// Capture before taking the listing; pass to `urlsWritten(since:among:)` afterwards.
    var generation: UInt64 { lock.withLock { generationValue } }

    func noteWrite(_ imageURLs: URL...) {
        lock.withLock {
            generationValue &+= 1
            for url in imageURLs { lastWriteByName[Self.key(url)] = generationValue }
        }
    }

    /// Folder-wide mutation (e.g. deleting `.photo_metadata`): every photo is flagged.
    func noteWriteAll() {
        lock.withLock {
            generationValue &+= 1
            lastWildcardWrite = generationValue
        }
    }

    func urlsWritten(since generation: UInt64, among urls: [URL]) -> Set<URL> {
        lock.withLock {
            guard generationValue > generation else { return [] }
            if lastWildcardWrite > generation { return Set(urls) }
            return Set(urls.filter { (lastWriteByName[Self.key($0)] ?? 0) > generation })
        }
    }

    private static func key(_ url: URL) -> String {
        url.lastPathComponent.precomposedStringWithCanonicalMapping
            .lowercased(with: Locale(identifier: "en_US_POSIX"))
    }
}

struct MetadataSidecarService: Sendable {

    nonisolated static let sidecarDirectoryName = ".photo_metadata"
    nonisolated static let voiceMemoTranscriptFieldName = "voiceMemoTranscript"
    nonisolated static let voiceMemoTranscriptDidChange = Notification.Name("com.aagedal.photo-agent.voice-memo-transcript-changed")
    /// Small JSON reads are cheap individually, but one task per sidecar creates thousands
    /// of queued jobs for large event folders. Bound admission to the Dispatch worker so
    /// cancellation stops queued reads and other metadata transactions can make progress.
    private nonisolated static let maxPendingReads = 12

    // MARK: - Directory Helpers

    private nonisolated func sidecarDirectory(for folderURL: URL) -> URL {
        folderURL.appendingPathComponent(Self.sidecarDirectoryName)
    }

    private nonisolated func sidecarFileURL(for imageURL: URL, in folderURL: URL) -> URL {
        let filename = imageURL.lastPathComponent
        return sidecarDirectory(for: folderURL).appendingPathComponent("\(filename).meta.json")
    }

    private nonisolated func legacySidecarFileURL(for imageURL: URL, in folderURL: URL) -> URL {
        let basename = imageURL.deletingPathExtension().lastPathComponent
        return sidecarDirectory(for: folderURL).appendingPathComponent("\(basename).meta.json")
    }

    private nonisolated func sidecarCandidateURLs(for imageURL: URL, in folderURL: URL) -> [URL] {
        let current = sidecarFileURL(for: imageURL, in: folderURL)
        let legacy = legacySidecarFileURL(for: imageURL, in: folderURL)
        if current == legacy { return [current] }
        return [current, legacy]
    }

    private nonisolated struct CarrierSnapshot: Sendable, Equatable {
        let url: URL
        let data: Data
        let isCurrent: Bool
        let isOwned: Bool
    }

    private nonisolated func entryExists(_ url: URL) throws -> Bool {
        do { _ = try FileManager.default.attributesOfItem(atPath: url.path); return true }
        catch let error as NSError where error.domain == NSCocoaErrorDomain
            && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) { return false }
    }

    private nonisolated func ownershipChanged(_ url: URL) -> CocoaError {
        let photoName = url.lastPathComponent.replacingOccurrences(of: ".meta.json", with: "")
        return CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: url.path,
            NSLocalizedDescriptionKey: String(localized: "The saved edits for \(photoName) changed while saving. Nothing was overwritten; reload the folder and try again.")])
    }

    private nonisolated func invalidOwnership(_ url: URL) -> CocoaError {
        CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path,
            NSLocalizedDescriptionKey: String(localized: "A saved edits file in the hidden .photo_metadata folder (\(url.lastPathComponent)) is damaged or doesn't match its photo, so it was left as it is.")])
    }

    private nonisolated func requireRegularFile(_ url: URL) throws {
        guard try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular else {
            throw invalidOwnership(url)
        }
    }

    private nonisolated func requireMetadataDirectory(in folderURL: URL) throws {
        let directory = sidecarDirectory(for: folderURL)
        if try entryExists(directory),
           try FileManager.default.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType != .typeDirectory {
            throw invalidOwnership(directory)
        }
    }

    private nonisolated func declaredOwner(in data: Data, at url: URL) throws -> String {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let owner = object["sourceFile"] as? String,
              !owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              owner != ".", owner != "..", !owner.contains("/"), !owner.contains("\\"), !owner.contains("\0") else {
            throw invalidOwnership(url)
        }
        return owner
    }

    private nonisolated func requireIncomingOwner(_ record: MetadataSidecar, imageURL: URL) throws {
        guard record.sourceFile == imageURL.lastPathComponent else { throw invalidOwnership(imageURL) }
        guard record.schemaVersion == MetadataSidecar.currentSchemaVersion else {
            throw EditorialJSONSchemaError.newerSchemaRequiresReadOnly(document: String(localized: "metadata sidecar"),
                found: record.schemaVersion, supported: MetadataSidecar.currentSchemaVersion)
        }
    }

    private nonisolated func carrierSnapshots(for imageURL: URL, in folderURL: URL) throws -> [CarrierSnapshot] {
        try requireMetadataDirectory(in: folderURL)
        let current = sidecarFileURL(for: imageURL, in: folderURL)
        return try sidecarCandidateURLs(for: imageURL, in: folderURL).compactMap { url in
            guard try entryExists(url) else { return nil }
            try requireRegularFile(url)
            let data = try Data(contentsOf: url)
            let owner = try declaredOwner(in: data, at: url)
            let isCurrent = url == current
            let isOwned = owner == imageURL.lastPathComponent
            guard !isCurrent || isOwned else { throw invalidOwnership(url) }
            return CarrierSnapshot(url: url, data: data, isCurrent: isCurrent, isOwned: isOwned)
        }
    }

    private nonisolated func decodeOwnedRecords(_ snapshots: [CarrierSnapshot]) throws -> [MetadataSidecar] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try snapshots.filter(\.isOwned).map { carrier in
            try EditorialJSONSchema.requireWritableVersion(in: carrier.data,
                supportedVersion: MetadataSidecar.currentSchemaVersion, documentName: String(localized: "metadata sidecar"),
                legacyKey: "version", unversionedLegacyVersion: 1)
            return try decoder.decode(MetadataSidecar.self, from: carrier.data)
        }
    }

    private nonisolated func ownedRecords(for imageURL: URL, in folderURL: URL) throws -> [MetadataSidecar] {
        try decodeOwnedRecords(carrierSnapshots(for: imageURL, in: folderURL))
    }

    /// Explicit association-only copy preserves the entire JSON graph, including future-schema
    /// fields and both owned naming generations. No copied record can adopt destination data.
    nonisolated func copySidecarsPreservingOpaqueFields(
        for sourceImageURL: URL, to destinationImageURL: URL, in folderURL: URL,
        beforeInstall: @Sendable () throws -> Void = {},
        install: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }
    ) throws {
        defer { MetadataSidecarWriteJournal.shared.noteWrite(destinationImageURL) }
        let snapshots = try carrierSnapshots(for: sourceImageURL, in: folderURL)
        let owned = snapshots.filter(\.isOwned)
        try requireMetadataDirectory(in: folderURL)
        let destinations = sidecarCandidateURLs(for: destinationImageURL, in: folderURL)
        for destination in destinations where try entryExists(destination) { throw ownershipChanged(destination) }
        guard !owned.isEmpty else { return }
        let directory = sidecarDirectory(for: folderURL)
        let staging = directory.appendingPathComponent(".copy-metadata-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }
        var prepared: [(staged: URL, destination: URL)] = []
        for carrier in owned {
            let destination = carrier.isCurrent
                ? sidecarFileURL(for: destinationImageURL, in: folderURL)
                : legacySidecarFileURL(for: destinationImageURL, in: folderURL)
            let data = Self.updatingSourceFile(in: carrier.data, to: destinationImageURL.lastPathComponent, sourceURL: carrier.url)
            let staged = staging.appendingPathComponent(destination.lastPathComponent)
            try data.write(to: staged, options: .atomic)
            prepared.append((staged, destination))
        }
        try beforeInstall()
        guard try snapshots == carrierSnapshots(for: sourceImageURL, in: folderURL) else { throw ownershipChanged(sourceImageURL) }
        for destination in destinations where try entryExists(destination) { throw ownershipChanged(destination) }
        var installed: [URL] = []
        do {
            for item in prepared {
                do {
                    try install(item.staged, item.destination)
                    installed.append(item.destination)
                } catch {
                    if !(try entryExists(item.staged)), try entryExists(item.destination) {
                        installed.append(item.destination)
                    }
                    throw error
                }
            }
        } catch {
            var residuals: [String] = []
            for destination in installed.reversed() {
                do { try FileManager.default.removeItem(at: destination) }
                catch { residuals.append(destination.path) }
            }
            if !residuals.isEmpty {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey:
                    String(localized: "Metadata copy failed; incomplete owned copies need cleanup: \(residuals.joined(separator: ", "))")])
            }
            throw error
        }
    }

    // MARK: - Load

    /// Filename discovery never authorizes adopting a different photo's document. Reads are
    /// non-mutating: ambiguous or unsupported carriers remain available for explicit recovery.
    nonisolated func loadSidecar(for imageURL: URL, in folderURL: URL) -> MetadataSidecar? {
        try? loadOwnedSidecarForMutation(for: imageURL, in: folderURL)
    }

    nonisolated func loadOwnedSidecarForMutation(for imageURL: URL, in folderURL: URL) throws -> MetadataSidecar? {
        try ownedRecords(for: imageURL, in: folderURL).first
    }

    /// Reads the app-owned transcript extension without making it part of the whole-record
    /// `MetadataSidecar` codec. Keeping it opaque to ordinary saves prevents an older app-side
    /// record from implicitly clearing review state it did not load.
    nonisolated func loadVoiceMemoTranscript(
        for imageURL: URL,
        in folderURL: URL
    ) throws -> VoiceMemoTranscriptRecord? {
        let owned = try carrierSnapshots(for: imageURL, in: folderURL).filter(\.isOwned)
        guard let carrier = owned.first else { return nil }
        _ = try decodeOwnedRecords([carrier])
        guard let object = try JSONSerialization.jsonObject(with: carrier.data) as? [String: Any],
              let graph = object[Self.voiceMemoTranscriptFieldName] else { return nil }
        guard JSONSerialization.isValidJSONObject(graph) else { throw invalidOwnership(carrier.url) }
        let data = try JSONSerialization.data(withJSONObject: graph)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(VoiceMemoTranscriptRecord.self, from: data)
    }

    @MetadataSidecarFilesystemActor
    func loadVoiceMemoTranscriptSerialized(
        for imageURL: URL,
        in folderURL: URL
    ) async throws -> VoiceMemoTranscriptRecord? {
        try Task.checkCancellation()
        return try await MetadataIOCoordinator.shared.withLock(
            MetadataIOKey.key(for: imageURL)
        ) { @MetadataSidecarFilesystemActor in
            try self.loadVoiceMemoTranscript(for: imageURL, in: folderURL)
        }
    }

    @MetadataSidecarFilesystemActor
    func loadAllSidecars(
        in folderURL: URL,
        beforeRead: @escaping @Sendable (URL) -> Void = { _ in }
    ) async -> [URL: MetadataSidecar] {
        guard !Task.isCancelled else { return [:] }
        do { try requireMetadataDirectory(in: folderURL) } catch { return [:] }
        let dir = sidecarDirectory(for: folderURL)
        guard FileManager.default.fileExists(atPath: dir.path) else { return [:] }

        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        ) else {
            return [:]
        }

        let jsonFiles = files.filter { $0.pathExtension == "json" }

        return await withTaskGroup(of: (URL, MetadataSidecar)?.self) { group in
            var iterator = jsonFiles.makeIterator()
            for _ in 0..<min(Self.maxPendingReads, jsonFiles.count) {
                guard let file = iterator.next() else { break }
                group.addTask { @MetadataSidecarFilesystemActor in
                    guard !Task.isCancelled else { return nil }
                    beforeRead(file)
                    return Self.decodeSidecar(at: file, folderURL: folderURL)
                }
            }
            var result: [URL: MetadataSidecar] = [:]
            result.reserveCapacity(jsonFiles.count)
            while let item = await group.next() {
                if let (imageURL, sidecar) = item {
                    result[imageURL] = sidecar
                }
                if !Task.isCancelled, let file = iterator.next() {
                    group.addTask { @MetadataSidecarFilesystemActor in
                        guard !Task.isCancelled else { return nil }
                        beforeRead(file)
                        return Self.decodeSidecar(at: file, folderURL: folderURL)
                    }
                }
            }
            return result
        }
    }

    /// Folder command discovery reports unsafe or unreadable carriers rather than hiding them.
    @MetadataSidecarFilesystemActor
    func discoverPendingSidecars(in folderURL: URL) async -> PendingMetadataDiscoveryResult {
        guard !Task.isCancelled else { return .init(records: [:], failures: [], wasCancelled: true) }
        var records: [URL: MetadataSidecar] = [:]
        var failures: [PendingMetadataDiscoveryFailure] = []
        let directory = sidecarDirectory(for: folderURL)
        do {
            try requireMetadataDirectory(in: folderURL)
            guard try entryExists(directory) else { return .init(records: [:], failures: []) }
            let files = try FileManager.default.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasSuffix(".meta.json") }
            for file in files.sorted(by: { $0.path < $1.path }) {
                if Task.isCancelled { break }
                do {
                    try requireRegularFile(file)
                    let owner = try declaredOwner(in: Data(contentsOf: file), at: file)
                    let image = folderURL.appendingPathComponent(owner)
                    guard sidecarCandidateURLs(for: image, in: folderURL).contains(where: {
                        $0.standardizedFileURL.resolvingSymlinksInPath().path == file.standardizedFileURL.resolvingSymlinksInPath().path
                    }),
                          SupportedImageFormats.isSupported(url: image) else { throw invalidOwnership(file) }
                    let record = try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: image)) { @MetadataSidecarFilesystemActor in
                        try self.loadOwnedSidecarForMutation(for: image, in: folderURL)
                    }
                    if let record, record.pendingChanges { records[image] = record }
                } catch { failures.append(.init(url: file, message: error.localizedDescription)) }
            }
        } catch { failures.append(.init(url: directory, message: error.localizedDescription)) }
        return .init(records: records, failures: failures, wasCancelled: Task.isCancelled)
    }

    @MetadataSidecarFilesystemActor
    func loadSidecars(
        for imageURLs: [URL], in folderURL: URL,
        beforeRead: @escaping @Sendable (URL) -> Void = { _ in }
    ) async -> [URL: MetadataSidecar] {
        guard !Task.isCancelled, !imageURLs.isEmpty else { return [:] }
        let requests = imageURLs.map { ($0, sidecarCandidateURLs(for: $0, in: folderURL)) }
        return await withTaskGroup(of: (URL, MetadataSidecar)?.self) { group in
            var iterator = requests.makeIterator()
            for _ in 0..<min(Self.maxPendingReads, requests.count) {
                guard let request = iterator.next() else { break }
                let (imageURL, _) = request
                group.addTask { @MetadataSidecarFilesystemActor in
                    guard !Task.isCancelled else { return nil }
                    beforeRead(imageURL)
                    guard let sidecar = try? self.loadOwnedSidecarForMutation(for: imageURL, in: folderURL) else { return nil }
                    return (imageURL, sidecar)
                }
            }
            var result: [URL: MetadataSidecar] = [:]
            result.reserveCapacity(imageURLs.count)
            while let item = await group.next() {
                if let (imageURL, sidecar) = item {
                    result[imageURL] = sidecar
                }
                if !Task.isCancelled, let request = iterator.next() {
                    let (imageURL, _) = request
                    group.addTask { @MetadataSidecarFilesystemActor in
                        guard !Task.isCancelled else { return nil }
                        beforeRead(imageURL)
                        guard let sidecar = try? self.loadOwnedSidecarForMutation(for: imageURL, in: folderURL) else { return nil }
                        return (imageURL, sidecar)
                    }
                }
            }
            return result
        }
    }

    /// Browser metadata-batch read. One listing of `.photo_metadata` decides which photos
    /// currently have a carrier, so photos without one cost no per-file probes; the result is
    /// authoritative for every URL in `imageURLs` (absent key = no readable owned sidecar,
    /// exactly what `loadSidecar(for:in:)` would report). A cached record is reused while one
    /// of its carriers is still listed; carriers that appeared since are read from disk.
    @MetadataSidecarFilesystemActor
    func loadSidecarsForBrowserBatch(
        _ imageURLs: [URL], in folderURL: URL,
        reusing cached: [URL: MetadataSidecar] = [:],
        beforeRead: @escaping @Sendable (URL) -> Void = { _ in }
    ) async -> [URL: MetadataSidecar] {
        guard !Task.isCancelled, !imageURLs.isEmpty else { return [:] }
        // Same outcomes as the per-file path: a missing directory means no carriers, and a
        // non-directory entry fails every ownership read.
        do { try requireMetadataDirectory(in: folderURL) } catch { return [:] }
        guard let names = try? FileManager.default.contentsOfDirectory(
            atPath: sidecarDirectory(for: folderURL).path
        ) else { return [:] }
        guard !names.isEmpty else { return [:] }
        // Over-approximate matches (case and Unicode normalization folded) only cost a
        // real read, which then decides; they can never hide an existing carrier.
        let listed = Set(names.map(Self.carrierNameKey))
        var result: [URL: MetadataSidecar] = [:]
        var toRead: [URL] = []
        for imageURL in imageURLs {
            let hasCarrier = sidecarCandidateURLs(for: imageURL, in: folderURL)
                .contains { listed.contains(Self.carrierNameKey($0.lastPathComponent)) }
            guard hasCarrier else { continue }
            if let record = cached[imageURL] {
                result[imageURL] = record
            } else {
                toRead.append(imageURL)
            }
        }
        guard !toRead.isEmpty else { return result }
        let loaded = await loadSidecars(for: toRead, in: folderURL, beforeRead: beforeRead)
        result.merge(loaded) { _, fresh in fresh }
        return result
    }

    private nonisolated static func carrierNameKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased(with: Locale(identifier: "en_US_POSIX"))
    }

    @MetadataSidecarFilesystemActor
    func imagesWithPendingChanges(in folderURL: URL) async -> Set<URL> {
        let sidecars = await loadAllSidecars(in: folderURL)
        return Set(sidecars.filter { $0.value.pendingChanges }.keys)
    }

    private nonisolated static func decodeSidecar(at file: URL, folderURL: URL) -> (URL, MetadataSidecar)? {
        do {
            let service = MetadataSidecarService()
            try service.requireRegularFile(file)
            let data = try Data(contentsOf: file)
            let owner = try service.declaredOwner(in: data, at: file)
            let imageURL = folderURL.appendingPathComponent(owner)
            // Foundation directory enumeration can return absolute/canonical URLs while
            // callers retain /var aliases or base-URL forms. Compare resolved filesystem paths,
            // preserving the exact expected carrier filename and the caller's result URL.
            let observedPath = file.resolvingSymlinksInPath().standardizedFileURL.path
            guard service.sidecarCandidateURLs(for: imageURL, in: folderURL).contains(where: {
                $0.lastPathComponent == file.lastPathComponent
                    && $0.resolvingSymlinksInPath().standardizedFileURL.path == observedPath
            }), let record = try service.loadOwnedSidecarForMutation(for: imageURL, in: folderURL) else { return nil }
            // Every carrier resolves through the canonical current record, so enumeration and
            // task completion order cannot let stale legacy metadata overwrite current edits.
            return (imageURL, record)
        } catch {
            sidecarLogger.warning("Preserving unreadable or unowned sidecar \(file.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }

    func pendingFieldNames(for imageURL: URL, in folderURL: URL) -> [String] {
        guard let sidecar = loadSidecar(for: imageURL, in: folderURL),
              sidecar.pendingChanges,
              let original = sidecar.imageMetadataSnapshot else {
            return []
        }
        return sidecar.metadata.changedFieldNames(from: original)
    }

    // MARK: - Save

    /// Replaces only the versioned transcript extension while retaining the complete editorial
    /// record and every unknown top-level or nested extension. The operation shares the same
    /// per-photo lock and Dispatch executor as metadata/history writes.
    /// Create-only automation boundary. The cross-process lease and in-process photo lock
    /// cover the absence check, exact source/audio validation and verified transcript write.
    @MetadataSidecarFilesystemActor
    func createVoiceMemoTranscriptSerialized(
        _ transcript: VoiceMemoTranscriptRecord,
        for imageURL: URL,
        in folderURL: URL,
        expectedSourceRevision: SourceImageRevision,
        expectedMemoURL: URL,
        expectedRelationshipRevision: VoiceMemoRelationshipRevision? = nil,
        beforeCommit: @escaping @Sendable () throws -> Void = {}
    ) async throws -> VoiceMemoTranscriptRecord {
        if let expectedRelationshipRevision {
            guard expectedRelationshipRevision.url == VoiceMemoCompanionRepository().recordURL(for: imageURL).standardizedFileURL else {
                throw VoiceMemoTranscriptionError.sourceChanged
            }
        }
        let reservation = try MCPProcessReservation.acquirePhoto(imageURL)
        defer { reservation.release() }
        return try await saveVoiceMemoTranscriptSerialized(transcript, for: imageURL, in: folderURL,
            createOnly: true, beforeCommit: {
                try beforeCommit()
                try expectedRelationshipRevision?.requireUnchanged()
                try VoiceMemoTranscriptionService.requireRegularInput(imageURL)
                try VoiceMemoTranscriptionService.requireRegularInput(expectedMemoURL)
                let expected = VoiceMemoAssociation(profileIdentifier: transcript.associationProfileIdentifier,
                    imageURL: imageURL.standardizedFileURL.resolvingSymlinksInPath(),
                    memoURL: expectedMemoURL.standardizedFileURL.resolvingSymlinksInPath())
                guard try VoiceMemoTranscriptionService.lookupRegularAssociation(for: imageURL) == .available(expected) else {
                    throw VoiceMemoTranscriptionError.sourceChanged
                }
                try Self.validateTranscriptInput(imageURL, byteCount: expectedSourceRevision.byteCount,
                    sha256: expectedSourceRevision.sha256)
                try Self.validateTranscriptInput(expectedMemoURL, byteCount: transcript.memoByteCount,
                    sha256: transcript.memoSHA256)
                guard try VoiceMemoTranscriptionService.lookupRegularAssociation(for: imageURL) == .available(expected) else {
                    throw VoiceMemoTranscriptionError.sourceChanged
                }
                try expectedRelationshipRevision?.requireUnchanged()
            })
    }

    private nonisolated static func validateTranscriptInput(_ url: URL, byteCount: Int64, sha256: String) throws {
        let io = SourceImageRevisionCaptureIO.system
        try VoiceMemoTranscriptionService.requireRegularInput(url)
        let before = try io.snapshot(url)
        let hash = try io.hash(url).lowercaseHexString
        let after = try io.snapshot(url)
        try VoiceMemoTranscriptionService.requireRegularInput(url)
        guard before.matches(after), after.byteCount == byteCount, hash == sha256 else {
            throw VoiceMemoTranscriptionError.sourceChanged
        }
    }

    @MetadataSidecarFilesystemActor
    func saveVoiceMemoTranscriptSerialized(
        _ transcript: VoiceMemoTranscriptRecord,
        for imageURL: URL,
        in folderURL: URL,
        createOnly: Bool = false,
        beforeCommit: @escaping @Sendable () throws -> Void = {}
    ) async throws -> VoiceMemoTranscriptRecord {
        defer { MetadataSidecarWriteJournal.shared.noteWrite(imageURL) }
        try Task.checkCancellation()
        guard transcript.schemaVersion == VoiceMemoTranscriptRecord.currentSchemaVersion else {
            throw EditorialJSONSchemaError.newerSchemaRequiresReadOnly(
                document: String(localized: "voice-memo transcript"),
                found: transcript.schemaVersion,
                supported: VoiceMemoTranscriptRecord.currentSchemaVersion
            )
        }
        return try await MetadataIOCoordinator.shared.withLock(
            MetadataIOKey.key(for: imageURL)
        ) { @MetadataSidecarFilesystemActor in
            // Retain every current/legacy carrier before reading its typed fields. Hashing in
            // beforeCommit may outlive an external editor; no newly captured carrier may turn
            // that stale typed record into authority to overwrite its current contents.
            let sourceTokens = try self.contentTokens(for: imageURL, in: folderURL)
            // Decode first so a newer nested transcript is rejected before lastModified or any
            // other carrier byte is touched.
            let currentTranscript = try self.loadVoiceMemoTranscript(for: imageURL, in: folderURL)
            if createOnly, currentTranscript != nil { throw VoiceMemoTranscriptionError.existingTranscript }
            let existing = try self.loadOwnedSidecarForMutation(for: imageURL, in: folderURL)
            let carrier = existing ?? MetadataSidecar(sourceFile: imageURL.lastPathComponent)
            try beforeCommit()
            if createOnly, try self.loadVoiceMemoTranscript(for: imageURL, in: folderURL) != nil {
                throw VoiceMemoTranscriptionError.existingTranscript
            }
            guard try self.contentTokens(for: imageURL, in: folderURL) == sourceTokens else {
                throw VoiceMemoTranscriptionError.sourceChanged
            }
            _ = try self.saveSidecar(carrier, for: imageURL, in: folderURL,
                expectedContentTokens: sourceTokens, preserveModificationDate: existing != nil)

            let currentURL = self.sidecarFileURL(for: imageURL, in: folderURL)
            let currentData = try Data(contentsOf: currentURL)
            if createOnly,
               let currentObject = try JSONSerialization.jsonObject(with: currentData) as? [String: Any],
               currentObject[Self.voiceMemoTranscriptFieldName] != nil {
                // An external writer can insert a review after carrier creation. Preserve
                // it; the carrier may already have changed, so this is possible-effects
                // uncertainty rather than the pre-write existingTranscript refusal.
                throw self.ownershipChanged(currentURL)
            }
            let patched = try Self.replacingVoiceMemoTranscript(
                in: currentData,
                with: transcript,
                sourceURL: currentURL
            )
            guard try Data(contentsOf: currentURL) == currentData else {
                throw self.ownershipChanged(currentURL)
            }
            try patched.write(to: currentURL, options: .atomic)
            guard let installed = try self.loadVoiceMemoTranscript(
                for: imageURL,
                in: folderURL
            ), try Self.encodedVoiceMemoTranscript(installed)
                == Self.encodedVoiceMemoTranscript(transcript) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            NotificationCenter.default.post(name: Self.voiceMemoTranscriptDidChange, object: imageURL.standardizedFileURL)
            return installed
        }
    }

    /// Explicitly clears only the app-owned transcript, preserving all editorial fields.
    @MetadataSidecarFilesystemActor
    func resetVoiceMemoTranscriptSerialized(for imageURL: URL, in folderURL: URL,
        beforeCommit: @escaping @Sendable () throws -> Void = {}) async throws {
        defer { MetadataSidecarWriteJournal.shared.noteWrite(imageURL) }
        try Task.checkCancellation()
        let reservation = try MCPProcessReservation.acquirePhoto(imageURL)
        defer { reservation.release() }
        try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            let tokens = try self.contentTokens(for: imageURL, in: folderURL)
            guard try self.loadVoiceMemoTranscript(for: imageURL, in: folderURL) != nil,
                  let carrier = try self.loadOwnedSidecarForMutation(for: imageURL, in: folderURL) else { return }
            try beforeCommit()
            guard try self.contentTokens(for: imageURL, in: folderURL) == tokens else {
                throw VoiceMemoTranscriptionError.sourceChanged
            }
            _ = try self.saveSidecar(carrier, for: imageURL, in: folderURL,
                expectedContentTokens: tokens, preserveModificationDate: true)
            let url = self.sidecarFileURL(for: imageURL, in: folderURL)
            let data = try Data(contentsOf: url)
            guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            object.removeValue(forKey: Self.voiceMemoTranscriptFieldName)
            let patched = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            guard try Data(contentsOf: url) == data else { throw self.ownershipChanged(url) }
            try patched.write(to: url, options: .atomic)
            guard try self.loadVoiceMemoTranscript(for: imageURL, in: folderURL) == nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        // An idempotent reset also refreshes badges that may still show old state.
        NotificationCenter.default.post(name: Self.voiceMemoTranscriptDidChange, object: imageURL.standardizedFileURL)
    }

    /// Foundation's ISO-8601 strategy stores whole seconds. Compare the canonical encoded
    /// representation rather than the pre-encoding `Date` values so a verified write with a
    /// fractional generation timestamp is not reported as corrupt.
    private nonisolated static func encodedVoiceMemoTranscript(
        _ transcript: VoiceMemoTranscriptRecord
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(transcript)
    }

    private nonisolated static func replacingVoiceMemoTranscript(
        in carrierData: Data,
        with transcript: VoiceMemoTranscriptRecord,
        sourceURL: URL
    ) throws -> Data {
        guard var carrier = try JSONSerialization.jsonObject(with: carrierData) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: sourceURL.path])
        }
        let encoded = try encodedVoiceMemoTranscript(transcript)
        guard var replacement = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: sourceURL.path])
        }
        if let old = carrier[voiceMemoTranscriptFieldName] as? [String: Any] {
            for (key, value) in old where !VoiceMemoTranscriptRecord.persistedJSONFieldNames.contains(key) {
                replacement[key] = value
            }
        }
        carrier[voiceMemoTranscriptFieldName] = replacement
        return try JSONSerialization.data(withJSONObject: carrier, options: [.prettyPrinted, .sortedKeys])
    }

    nonisolated enum OrientationDraftMutation {
        case preserve
        /// Caller holds the photo lock and has separately checked its source/JSON/XMP tokens.
        case replace(expected: MetadataOrientationDraft?, with: MetadataOrientationDraft?)
    }

    /// Whole-record writers must acknowledge rotation separately from their editorial payload.
    @MetadataSidecarFilesystemActor
    func requireNoPendingOrientation(for imageURL: URL, in folderURL: URL) async throws {
        try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            if try self.loadOwnedSidecarForMutation(for: imageURL, in: folderURL)?.orientationDraft != nil {
                throw PendingOrientationWriteError()
            }
        }
    }

    @discardableResult
    nonisolated func saveSidecar(_ sidecar: MetadataSidecar, for imageURL: URL, in folderURL: URL,
        orientationMutation: OrientationDraftMutation = .preserve,
        expectedContentTokens: [Data?]? = nil
    ) throws -> MetadataSidecar {
        try saveSidecar(sidecar, for: imageURL, in: folderURL, orientationMutation: orientationMutation,
            expectedContentTokens: expectedContentTokens, preserveModificationDate: false)
    }

    /// Transcript extension updates preserve the editorial revision used by loaded editors.
    @discardableResult
    private nonisolated func saveSidecar(_ sidecar: MetadataSidecar, for imageURL: URL, in folderURL: URL,
        orientationMutation: OrientationDraftMutation = .preserve,
        expectedContentTokens: [Data?]? = nil,
        preserveModificationDate: Bool
    ) throws -> MetadataSidecar {
        defer { MetadataSidecarWriteJournal.shared.noteWrite(imageURL) }
        try requireIncomingOwner(sidecar, imageURL: imageURL)
        let snapshots = try carrierSnapshots(for: imageURL, in: folderURL)
        if let expectedContentTokens {
            let capturedTokens = sidecarCandidateURLs(for: imageURL, in: folderURL).map { url in
                snapshots.first(where: { $0.url == url })?.data
            }
            guard capturedTokens == expectedContentTokens else { throw ownershipChanged(imageURL) }
        }
        let owned = snapshots.filter(\.isOwned)
        let current = try decodeOwnedRecords(owned).first
        var updatedSidecar = sidecar
        switch orientationMutation {
        case .preserve:
            if let current { updatedSidecar.orientationDraft = current.orientationDraft }
        case .replace(let expected, let replacement):
            guard current?.orientationDraft == expected else { throw ownershipChanged(imageURL) }
            updatedSidecar.orientationDraft = replacement
        }
        if let draft = updatedSidecar.orientationDraft {
            guard (1...8).contains(draft.expectedOrientation), (1...8).contains(draft.targetOrientation),
                  (1...8).contains(draft.expectedEmbeddedOrientation),
                  draft.expectedXMPSidecarOrientation.map({ (1...8).contains($0) }) ?? true else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            updatedSidecar.pendingChanges = true
        }
        updatedSidecar.schemaVersion = MetadataSidecar.currentSchemaVersion
        if !preserveModificationDate { updatedSidecar.lastModified = Date() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        var data = try encoder.encode(updatedSidecar)
        if let existing = owned.first {
            data = Self.preservingUnknownFields(from: existing.data, in: data)
        }
        let dir = sidecarDirectory(for: folderURL)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard try snapshots == carrierSnapshots(for: imageURL, in: folderURL) else { throw ownershipChanged(imageURL) }
        let currentURL = sidecarFileURL(for: imageURL, in: folderURL)
        try data.write(to: currentURL, options: .atomic)
        // Only a sole owned legacy document was migrated into this new current record. When
        // both generations already exist, keep legacy's distinct opaque data rather than erase
        // it. Proven foreign legacy documents never contribute fields or enter cleanup.
        if owned.count == 1, let legacy = owned.first, !legacy.isCurrent {
            do {
                try requireRegularFile(legacy.url)
                if try Data(contentsOf: legacy.url) == legacy.data {
                    try FileManager.default.removeItem(at: legacy.url)
                }
            } catch {
                sidecarLogger.warning("Current metadata was saved; legacy cleanup retained \(legacy.url.path, privacy: .private): \(error.localizedDescription, privacy: .private)")
            }
        }
        return updatedSidecar
    }

    /// Updates only `variableProvenance` in the photo's app sidecar without changing editorial
    /// metadata or `pendingChanges`. Used when an empty variable anchor is placed in an already
    /// empty field, or when external-edit reconciliation archives obsolete provenance.
    @MetadataSidecarFilesystemActor
    func saveVariableProvenanceSerialized(
        _ provenance: MetadataVariableProvenance?,
        fallbackMetadata: IPTCMetadata,
        for imageURL: URL,
        in folderURL: URL
    ) async throws -> MetadataSidecar? {
        try Task.checkCancellation()
        return try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            let current = try self.loadOwnedSidecarForMutation(for: imageURL, in: folderURL)
            let normalized = provenance?.normalizedForPersistence
            if current == nil && normalized == nil { return nil }
            var updated = current ?? MetadataSidecar(
                sourceFile: imageURL.lastPathComponent,
                pendingChanges: false,
                metadata: fallbackMetadata,
                imageMetadataSnapshot: fallbackMetadata
            )
            guard updated.variableProvenance != normalized else { return updated }
            updated.variableProvenance = normalized
            return try self.saveSidecar(
                updated,
                for: imageURL,
                in: folderURL,
                preserveModificationDate: current != nil
            )
        }
    }

    /// Mutates only `variableProvenance` in the photo's app sidecar under the photo lock, so the
    /// change lands on whatever record a preceding write installed. `fallbackMetadata` seeds a
    /// new sidecar when the photo has none.
    func updateVariableProvenanceSerialized(
        fallbackMetadata: IPTCMetadata,
        for imageURL: URL,
        in folderURL: URL,
        mutation: @escaping @Sendable (inout MetadataVariableProvenance) -> Void
    ) async throws -> MetadataSidecar? {
        try Task.checkCancellation()
        return try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            let current = try self.loadOwnedSidecarForMutation(for: imageURL, in: folderURL)
            var provenance = current?.variableProvenance ?? MetadataVariableProvenance()
            mutation(&provenance)
            let normalized = provenance.normalizedForPersistence
            if current == nil && normalized == nil { return nil }
            var updated = current ?? MetadataSidecar(
                sourceFile: imageURL.lastPathComponent,
                pendingChanges: false,
                metadata: fallbackMetadata,
                imageMetadataSnapshot: fallbackMetadata
            )
            guard updated.variableProvenance != normalized else { return updated }
            updated.variableProvenance = normalized
            return try self.saveSidecar(
                updated,
                for: imageURL,
                in: folderURL,
                preserveModificationDate: current != nil
            )
        }
    }

    /// Builds batch metadata and its history from the same revision under the photo lock.
    /// The fallback is used only when no current or legacy record exists.
    @MetadataSidecarFilesystemActor
    func updateMetadataSerialized(
        for imageURL: URL,
        in folderURL: URL,
        fallback: IPTCMetadata,
        pendingChanges: Bool,
        timestamp: Date = Date(),
        beforeRevisionCheck: @escaping @Sendable (Int) -> Void = { _ in },
        mutation: @escaping @Sendable (inout IPTCMetadata) -> Void
    ) async throws -> MetadataSidecar {
        try Task.checkCancellation()
        return try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            for attempt in 0..<4 {
                let tokens = try self.contentTokens(for: imageURL, in: folderURL)
                let current = try self.loadOwnedSidecarForMutation(for: imageURL, in: folderURL)
                let previous = current?.metadata ?? fallback
                var metadata = previous
                mutation(&metadata)
                var history = current?.history ?? []
                history.append(contentsOf: MetadataHistoryEntry.changes(
                    from: previous, to: metadata, timestamp: timestamp
                ))
                history.trimToHistoryLimit()
                let reconciledProvenance = current?.variableProvenance?
                    .reconciling(with: metadata, timestamp: timestamp)
                    .reconciled
                    .normalizedForPersistence
                let sidecar = MetadataSidecar(
                    sourceFile: imageURL.lastPathComponent,
                    lastModified: timestamp,
                    pendingChanges: pendingChanges,
                    metadata: metadata,
                    imageMetadataSnapshot: pendingChanges
                        ? (current == nil ? fallback : current?.imageMetadataSnapshot) : metadata,
                    history: history,
                    variableProvenance: reconciledProvenance
                )
                beforeRevisionCheck(attempt)
                await Task.yield()
                guard try self.contentTokens(for: imageURL, in: folderURL) == tokens else { continue }
                let saved = try self.saveSidecar(sidecar, for: imageURL, in: folderURL)
                guard let installed = self.loadSidecar(for: imageURL, in: folderURL),
                      Self.samePersistedRecord(installed, saved) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                return installed
            }
            throw CocoaError(.fileWriteFileExists, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "The metadata sidecar kept changing while the batch edit was being saved.")
            ])
        }
    }

    /// Serializes the complete JSON history transaction for one photo. History entries captured
    /// by Caption/Metadata/face workflows are treated as field mutations and replayed onto the
    /// latest on-disk record. This prevents a complete-but-stale draft from erasing an unrelated
    /// field saved while that draft was queued.
    @MetadataSidecarFilesystemActor
    func saveSidecarMergingHistorySerialized(
        _ sidecar: MetadataSidecar,
        for imageURL: URL,
        in folderURL: URL,
        beforeRevisionCheck: @escaping @Sendable (Int) -> Void = { _ in }
    ) async throws -> MetadataSidecar {
        try requireIncomingOwner(sidecar, imageURL: imageURL)
        return try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            for attempt in 0..<4 {
                let sourceTokens = try self.contentTokens(for: imageURL, in: folderURL)
                let current = try self.loadOwnedSidecarForMutation(for: imageURL, in: folderURL)
                let merged = Self.mergingHistory(sidecar, onto: current)

                beforeRevisionCheck(attempt)
                await Task.yield()
                guard try self.contentTokens(for: imageURL, in: folderURL) == sourceTokens else {
                    continue
                }

                let saved = try self.saveSidecar(merged, for: imageURL, in: folderURL)
                guard let readBack = self.loadSidecar(for: imageURL, in: folderURL),
                      Self.samePersistedRecord(readBack, saved)
                else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                return readBack
            }
            throw CocoaError(.fileWriteFileExists, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "The metadata sidecar kept changing while the edit was being saved.")
            ])
        }
    }

    /// A replay is an immutable editorial mutation, not permission to replace a whole record.
    /// Keep its receipt with the queued request across retries, including after a partial commit.
    /// Finish a previously committed-but-unverified variable completion only when its exact
    /// candidate and already-verified physical destinations remain unchanged. This does no writes.
    @MetadataSidecarFilesystemActor
    func verifyCompletedVariableRecord(_ expected: MetadataSidecar,
        evidence: MetadataSidecarReplayCreationEvidence, for imageURL: URL, in folderURL: URL
    ) async throws -> MetadataSidecar {
        try Task.checkCancellation()
        return try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            let tokens = try self.contentTokens(for: imageURL, in: folderURL)
            guard !expected.pendingChanges,
                  let current = try self.loadOwnedSidecarForMutation(for: imageURL, in: folderURL),
                  Self.samePersistedRecord(current, expected) else { throw self.ownershipChanged(imageURL) }
            try await self.validateCompletionSource(evidence.sourceRevision, at: imageURL)
            guard try self.xmpBytes(for: imageURL) == evidence.xmpData,
                  try self.contentTokens(for: imageURL, in: folderURL) == tokens else {
                throw self.ownershipChanged(imageURL)
            }
            return current
        }
    }

    @MetadataSidecarFilesystemActor
    func requirePreparedVariableRecord(_ expected: MetadataSidecar, for imageURL: URL, in folderURL: URL) async throws {
        try Task.checkCancellation()
        try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            let current = try self.loadOwnedSidecarForMutation(for: imageURL, in: folderURL)
            guard Self.sameOptionalRecord(current, expected) else {
                throw self.ownershipChanged(imageURL)
            }
        }
    }

    @MetadataSidecarFilesystemActor
    func replayHistoryToJSON(_ request: MetadataSidecarReplayRequest,
        expectedBaseline: MetadataSidecar? = nil, requiresExactBaseline: Bool = false,
        allowsEmptyPreparation: Bool = false,
        beforeJSONCommit: @escaping @Sendable () throws -> Void = {},
        afterJSONCommit: @escaping @Sendable () throws -> Void = {}
    ) async -> MetadataSidecarPersistenceResult {
        await replayHistoryAndMirrorXMP(request, mirrorXMP: false,
            expectedJSONBaseline: expectedBaseline, requiresExactJSONBaseline: requiresExactBaseline,
            allowsEmptyJSONPreparation: allowsEmptyPreparation,
            beforeJSONCommit: beforeJSONCommit, afterJSONCommit: afterJSONCommit)
    }

    @MetadataSidecarFilesystemActor
    func replayHistoryAndMirrorXMP(
        _ request: MetadataSidecarReplayRequest,
        mirrorXMP: Bool = true,
        expectedJSONBaseline: MetadataSidecar? = nil, requiresExactJSONBaseline: Bool = false,
        allowsEmptyJSONPreparation: Bool = false,
        beforeJSONCommit: @escaping @Sendable () throws -> Void = {},
        afterJSONCommit: @escaping @Sendable () throws -> Void = {},
        beforeXMPCommit: @escaping @Sendable () throws -> Void = {},
        afterXMPCommit: @escaping @Sendable () throws -> Void = {}
    ) async -> MetadataSidecarPersistenceResult {
        guard !Task.isCancelled else {
            return .init(installedSidecar: nil, wroteXMPSidecar: false, wasCancelled: true, failure: nil)
        }
        return await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: request.imageURL)) { @MetadataSidecarFilesystemActor in
            var installed: MetadataSidecar?
            var committed = false
            let xmpReceipt = MetadataSidecarXMPCommitReceipt()
            var stage = MetadataSidecarPersistenceResult.FailureStage.metadataSidecar
            do {
                try self.requireIncomingOwner(request.sidecar, imageURL: request.imageURL)
                let tokens = try self.contentTokens(for: request.imageURL, in: request.folderURL)
                var current = try self.loadOwnedSidecarForMutation(for: request.imageURL, in: request.folderURL)
                // A transcript can create an extension-only carrier after Caption loaded the
                // photo. Its empty metadata is not an editorial baseline. Replay the captured
                // photo baseline while retaining the transcript and all opaque fields on save.
                if !requiresExactJSONBaseline, !request.receipt.hasCommitted, request.baselineHistory.isEmpty,
                   let carrier = current, !carrier.pendingChanges, carrier.history.isEmpty,
                   carrier.imageMetadataSnapshot == nil, carrier.orientationDraft == nil,
                   Self.persistedMetadataEqual(carrier.metadata, IPTCMetadata()),
                   try self.loadVoiceMemoTranscript(for: request.imageURL, in: request.folderURL) != nil {
                    current?.metadata = request.baselineMetadata
                    current?.imageMetadataSnapshot = request.sidecar.imageMetadataSnapshot
                }
                guard !request.receipt.creationEvidenceInvalidated else { throw Self.replayConflict() }
                if requiresExactJSONBaseline, !request.receipt.hasCommitted,
                   !Self.sameOptionalRecord(current, expectedJSONBaseline) { throw Self.replayConflict() }

                if !mirrorXMP, let expected = request.receipt.committedRecord,
                   !Self.sameOptionalRecord(current, expected) { throw Self.replayConflict() }
                let merged: MetadataSidecar
                if allowsEmptyJSONPreparation {
                    // A real interpolation may equal an already-saved target while the physical
                    // photo still differs. Prepare that exact existing record without inventing
                    // a history event or treating an empty replay as a generic overwrite.
                    guard !mirrorXMP, requiresExactJSONBaseline, request.changes.isEmpty,
                          request.baselineRecordExisted, request.sidecar.pendingChanges,
                          let current,
                          Self.persistedMetadataEqual(current.metadata, request.sidecar.metadata),
                          Self.persistedMetadataEqual(request.baselineMetadata, request.sidecar.metadata),
                          current.history.map(Self.eventPayload) == request.baselineHistory.map(Self.eventPayload),
                          current.imageMetadataSnapshot == request.sidecar.imageMetadataSnapshot,
                          current.orientationDraft == request.sidecar.orientationDraft else { throw Self.replayConflict() }
                    var pending = current
                    pending.pendingChanges = true
                    if let incomingProvenance = request.sidecar.variableProvenance {
                        pending.variableProvenance = MetadataVariableProvenance.merged(
                            existing: current.variableProvenance,
                            incoming: incomingProvenance,
                            modifiedFieldKeys: [],
                            resultingMetadata: pending.metadata
                        )
                    }
                    merged = pending
                } else { merged = try Self.replaying(request, onto: current) }

                let creating = request.receipt.creationMirrorCompleted ? nil : request.creationEvidence
                try beforeJSONCommit()
                if let creating {
                    let source = try await SourceImageRevision.capture(at: request.imageURL)
                    guard source.canonicalURL == creating.sourceRevision.canonicalURL,
                          source.relationship(to: creating.sourceRevision) == .exactRevision,
                          try self.xmpBytes(for: request.imageURL) == (request.receipt.creationInstalledXMPData ?? creating.xmpData) else {
                        if request.receipt.hasCommitted { request.receipt.markCreationEvidenceInvalidated() }
                        throw Self.replayConflict()
                    }
                }
                guard try self.contentTokens(for: request.imageURL, in: request.folderURL) == tokens else {
                    throw self.ownershipChanged(request.imageURL)
                }
                if let current, Self.samePersistedRecord(current, merged) {
                    installed = current
                    request.receipt.markCommitted(mirrorXMP ? nil : current)
                } else {
                    let saved = try self.saveSidecar(merged, for: request.imageURL, in: request.folderURL)
                    committed = true
                    request.receipt.markCommitted(mirrorXMP ? nil : saved)
                    try afterJSONCommit()
                    guard let readBack = self.loadSidecar(for: request.imageURL, in: request.folderURL),
                          Self.samePersistedRecord(readBack, saved) else { throw CocoaError(.fileReadCorruptFile) }
                    installed = readBack
                }
                if !mirrorXMP {
                    // This explicit JSON-only intent has no companion phase. Its owner retains
                    // separate physical evidence if a later verified physical write is requested.
                    request.receipt.markCreationMirrorCompleted()
                    return .init(installedSidecar: installed, wroteXMPSidecar: false,
                        wasCancelled: false, failure: nil, skippedXMPSidecar: true)
                }
                let authoritativeTokens = try self.contentTokens(for: request.imageURL, in: request.folderURL)
                let xmp = XMPSidecarService()
                let xmpData = try self.xmpBytes(for: request.imageURL)
                stage = .xmpSidecar
                try beforeXMPCommit()
                if let creating {
                    let source = try await SourceImageRevision.capture(at: request.imageURL)
                    guard source.canonicalURL == creating.sourceRevision.canonicalURL,
                          source.relationship(to: creating.sourceRevision) == .exactRevision,
                          xmpData == (request.receipt.creationInstalledXMPData ?? creating.xmpData),
                          try self.xmpBytes(for: request.imageURL) == (request.receipt.creationInstalledXMPData ?? creating.xmpData) else {
                        // Once JSON committed, retry must not silently adopt the newly changed
                        // creation baseline. Keep this request in explicit scoped recovery.
                        request.receipt.markCreationEvidenceInvalidated()
                        throw Self.replayConflict()
                    }
                }
                guard try self.contentTokens(for: request.imageURL, in: request.folderURL) == authoritativeTokens else {
                    throw self.ownershipChanged(request.imageURL)
                }
                _ = try await xmp.writeMetadataInHeldTransaction(merged.metadata,
                    for: request.imageURL, expectedSnapshot: .init(data: xmpData),
                    onlyIfExisting: false, replaceDevelopSettings: false, replaceOrientation: false,
                    onInstalled: {
                        xmpReceipt.record($0)
                        if creating != nil { request.receipt.markCreationMirrorInstalled($0.data) }
                    })
                try afterXMPCommit()
                if let creating {
                    let source = try await SourceImageRevision.capture(at: request.imageURL)
                    guard source.canonicalURL == creating.sourceRevision.canonicalURL,
                          source.relationship(to: creating.sourceRevision) == .exactRevision,
                          try self.xmpBytes(for: request.imageURL) == request.receipt.creationInstalledXMPData else {
                        request.receipt.markCreationEvidenceInvalidated()
                        throw Self.replayConflict()
                    }
                    request.receipt.markCreationMirrorCompleted()
                }
                guard let verifiedXMP = xmpReceipt.snapshot,
                      try self.xmpBytes(for: request.imageURL) == verifiedXMP.data,
                      try self.contentTokens(for: request.imageURL, in: request.folderURL) == authoritativeTokens else {
                    throw DescriptiveMetadataWriteError.staleXMPSidecar(xmp.sidecarURL(for: request.imageURL))
                }
                request.receipt.markVerifiedXMP(verifiedXMP, record: installed)
                return .init(installedSidecar: installed, wroteXMPSidecar: true, wasCancelled: false, failure: nil,
                    writtenXMPMetadata: self.metadataFromXMPReceipt(xmpReceipt, imageURL: request.imageURL),
                    writtenXMPSnapshot: verifiedXMP)
            } catch {
                return .init(installedSidecar: installed, wroteXMPSidecar: xmpReceipt.snapshot != nil,
                    wasCancelled: error is CancellationError,
                    failure: error is CancellationError ? nil : .init(stage: stage, message: error.localizedDescription,
                        kind: error is MetadataSidecarReplayConflict ? .replayConflict : .io),
                    committedButUnverifiedSidecarURL: committed && installed == nil
                        ? self.sidecarFileURL(for: request.imageURL, in: request.folderURL) : nil)
            }
        }
    }

    nonisolated struct WriteCompletionSnapshot: Sendable {
        let imageURL: URL
        let folderURL: URL
        fileprivate let tokens: [Data?]
        fileprivate let xmpData: Data?
        fileprivate let allowsPendingOrientation: Bool
    }

    /// Capture before an embedded write or explicit XMP/technical save. Nil explicitly expects
    /// absence; it does not authorize adopting an independently created draft.
    @MetadataSidecarFilesystemActor
    func captureWriteCompletionSnapshot(
        for imageURL: URL, in folderURL: URL, expectedSidecar: MetadataSidecar?,
        expectedTechnicalMetadata: IPTCMetadata?,
        expectedXMPSnapshot: XMPSidecarWriteSnapshot? = nil,
        allowPendingOrientation: Bool = false
    ) async throws -> WriteCompletionSnapshot {
        try Task.checkCancellation()
        return try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            let tokens = try self.contentTokens(for: imageURL, in: folderURL)
            let current = try self.loadOwnedSidecarForMutation(for: imageURL, in: folderURL)
            if !allowPendingOrientation, current?.orientationDraft != nil { throw PendingOrientationWriteError() }
            guard Self.sameOptionalRecord(current, expectedSidecar) else { throw self.ownershipChanged(imageURL) }
            let xmpData = try self.xmpBytes(for: imageURL)
            let technical = PhotoSidecarOwnership.applyingDevelopOwnership(
                xmpData.flatMap { XMPSidecarService().loadSidecar(fromData: $0,
                    imageAspect: { ImagePixelAspect.aspect(at: imageURL) }) },
                for: imageURL)
            guard xmpData == nil || technical != nil else {
                throw DescriptiveMetadataWriteError.staleXMPSidecar(XMPSidecarService().sidecarURL(for: imageURL))
            }
            if let expectedXMPSnapshot {
                // Parsed mask identities are regenerated on each read. Exact captured bytes are
                // stronger evidence for callers that carry the complete physical XMP baseline.
                guard xmpData == expectedXMPSnapshot.data else {
                    throw DescriptiveMetadataWriteError.staleXMPSidecar(XMPSidecarService().sidecarURL(for: imageURL))
                }
            } else {
                guard technical?.cameraRaw == expectedTechnicalMetadata?.cameraRaw,
                      technical?.exifOrientation == expectedTechnicalMetadata?.exifOrientation else {
                    throw DescriptiveMetadataWriteError.staleXMPSidecar(XMPSidecarService().sidecarURL(for: imageURL))
                }
            }
            return WriteCompletionSnapshot(imageURL: imageURL, folderURL: folderURL,
                tokens: tokens, xmpData: xmpData, allowsPendingOrientation: allowPendingOrientation)
        }
    }

    /// The caller owns this photo's MetadataIOCoordinator lock (e.g. an embedded engine).
    @MetadataSidecarFilesystemActor
    func validateWriteCompletionInHeldTransaction(_ snapshot: WriteCompletionSnapshot,
                                                  sourceRevision: SourceImageRevision) async throws {
        guard try contentTokens(for: snapshot.imageURL, in: snapshot.folderURL) == snapshot.tokens,
              try xmpBytes(for: snapshot.imageURL) == snapshot.xmpData else {
            throw ownershipChanged(snapshot.imageURL)
        }
        try await validateCompletionSource(sourceRevision, at: snapshot.imageURL)
        guard try contentTokens(for: snapshot.imageURL, in: snapshot.folderURL) == snapshot.tokens,
              try xmpBytes(for: snapshot.imageURL) == snapshot.xmpData else {
            throw ownershipChanged(snapshot.imageURL)
        }
    }

    @MetadataSidecarFilesystemActor
    private func validateCompletionSource(_ expected: SourceImageRevision, at imageURL: URL) async throws {
        let actual = try await SourceImageRevision.capture(at: imageURL)
        guard actual.canonicalURL == expected.canonicalURL, actual.sha256 == expected.sha256 else {
            throw ownershipChanged(imageURL)
        }
    }

    /// Complete only the captured revision. A failed XMP write leaves the pending JSON untouched;
    /// a later JSON failure reports the committed XMP separately. No rollback of an embedded write
    /// that preceded this call is implied by a conflict.
    @MetadataSidecarFilesystemActor
    func completeSidecarAndMirrorXMP(
        _ sidecar: MetadataSidecar,
        snapshot: WriteCompletionSnapshot,
        mirrorOnlyIfExisting: Bool = false,
        replaceDevelopSettings: Bool = false,
        replaceOrientation: Bool = false,
        expectedSourceRevision: SourceImageRevision? = nil,
        verifyWrittenMetadata: (@Sendable (IPTCMetadata) throws -> Void)? = nil,
        beforeXMPCommit: @escaping @Sendable () throws -> Void = {},
        beforeJSONCommit: @escaping @Sendable () throws -> Void = {},
        afterJSONCommit: @escaping @Sendable () throws -> Void = {},
        validateCommitAuthority: @escaping @Sendable () throws -> Void = {}
    ) async -> MetadataSidecarPersistenceResult {
        guard !Task.isCancelled else {
            return .init(installedSidecar: nil, wroteXMPSidecar: false, wasCancelled: true, failure: nil)
        }
        return await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: snapshot.imageURL)) { @MetadataSidecarFilesystemActor in
            var installed: MetadataSidecar?
            var committed = false
            var wroteXMP = false
            var skippedXMP = false
            let xmpReceipt = MetadataSidecarXMPCommitReceipt()
            var stage = MetadataSidecarPersistenceResult.FailureStage.metadataSidecar
            do {
                try self.requireIncomingOwner(sidecar, imageURL: snapshot.imageURL)
                if snapshot.allowsPendingOrientation,
                   try self.loadOwnedSidecarForMutation(for: snapshot.imageURL, in: snapshot.folderURL)?.orientationDraft != nil,
                   (!sidecar.pendingChanges || replaceOrientation) { throw PendingOrientationWriteError() }
                guard try self.contentTokens(for: snapshot.imageURL, in: snapshot.folderURL) == snapshot.tokens,
                      try self.xmpBytes(for: snapshot.imageURL) == snapshot.xmpData else {
                    throw self.ownershipChanged(snapshot.imageURL)
                }
                if let expectedSourceRevision {
                    try await self.validateCompletionSource(expectedSourceRevision, at: snapshot.imageURL)
                }
                stage = .xmpSidecar
                try beforeXMPCommit()
                guard try self.contentTokens(for: snapshot.imageURL, in: snapshot.folderURL) == snapshot.tokens else {
                    throw self.ownershipChanged(snapshot.imageURL)
                }
                if let expectedSourceRevision {
                    try await self.validateCompletionSource(expectedSourceRevision, at: snapshot.imageURL)
                }
                guard try self.contentTokens(for: snapshot.imageURL, in: snapshot.folderURL) == snapshot.tokens else {
                    throw self.ownershipChanged(snapshot.imageURL)
                }
                wroteXMP = try await XMPSidecarService().writeMetadataInHeldTransaction(sidecar.metadata,
                    for: snapshot.imageURL, expectedSnapshot: .init(data: snapshot.xmpData),
                    onlyIfExisting: mirrorOnlyIfExisting, replaceDevelopSettings: replaceDevelopSettings,
                    replaceOrientation: replaceOrientation, onInstalled: { xmpReceipt.record($0) },
                    validateCommitAuthority: validateCommitAuthority)
                skippedXMP = !wroteXMP
                stage = .metadataSidecar
                try beforeJSONCommit()
                let committedXMP = xmpReceipt.snapshot ?? XMPSidecarWriteSnapshot(data: snapshot.xmpData)
                guard try self.contentTokens(for: snapshot.imageURL, in: snapshot.folderURL) == snapshot.tokens,
                      try self.xmpBytes(for: snapshot.imageURL) == committedXMP.data else {
                    throw self.ownershipChanged(snapshot.imageURL)
                }
                if let expectedSourceRevision {
                    try await self.validateCompletionSource(expectedSourceRevision, at: snapshot.imageURL)
                }
                if wroteXMP, let verifyWrittenMetadata {
                    guard let actual = self.metadataFromXMPReceipt(xmpReceipt, imageURL: snapshot.imageURL) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    try verifyWrittenMetadata(actual)
                }
                // The source hash above awaits another actor; recheck carriers after that await.
                guard try self.contentTokens(for: snapshot.imageURL, in: snapshot.folderURL) == snapshot.tokens,
                      try self.xmpBytes(for: snapshot.imageURL) == committedXMP.data else {
                    throw self.ownershipChanged(snapshot.imageURL)
                }
                try validateCommitAuthority()
                let saved = try self.saveSidecar(sidecar, for: snapshot.imageURL, in: snapshot.folderURL)
                committed = true
                try afterJSONCommit()
                try validateCommitAuthority()
                guard let readBack = self.loadSidecar(for: snapshot.imageURL, in: snapshot.folderURL),
                      Self.samePersistedRecord(readBack, saved) else { throw CocoaError(.fileReadCorruptFile) }
                installed = readBack
                return .init(installedSidecar: installed, wroteXMPSidecar: wroteXMP,
                    wasCancelled: false, failure: nil, skippedXMPSidecar: skippedXMP,
                    writtenXMPMetadata: self.metadataFromXMPReceipt(xmpReceipt, imageURL: snapshot.imageURL),
                    writtenXMPSnapshot: xmpReceipt.snapshot)
            } catch {
                return .init(installedSidecar: installed, wroteXMPSidecar: wroteXMP || xmpReceipt.snapshot != nil,
                    wasCancelled: error is CancellationError,
                    failure: error is CancellationError ? nil : .init(stage: stage, message: error.localizedDescription),
                    committedButUnverifiedSidecarURL: committed && installed == nil
                        ? self.sidecarFileURL(for: snapshot.imageURL, in: snapshot.folderURL) : nil,
                    skippedXMPSidecar: skippedXMP, writtenXMPSnapshot: xmpReceipt.snapshot)
            }
        }
    }

    private nonisolated func metadataFromXMPReceipt(_ receipt: MetadataSidecarXMPCommitReceipt,
                                                   imageURL: URL) -> IPTCMetadata? {
        // A RAW+JPEG pair's stem crs belongs to the RAW, never to the JPEG's editor state.
        PhotoSidecarOwnership.applyingDevelopOwnership(
            receipt.snapshot?.data.flatMap { XMPSidecarService().loadSidecar(fromData: $0,
                imageAspect: { ImagePixelAspect.aspect(at: imageURL) }) },
            for: imageURL)
    }

    private nonisolated func xmpBytes(for imageURL: URL) throws -> Data? {
        let url = XMPSidecarService().sidecarURL(for: imageURL)
        guard try entryExists(url) else { return nil }
        try requireRegularFile(url)
        return try Data(contentsOf: url)
    }

    private nonisolated static func sameOptionalRecord(_ lhs: MetadataSidecar?, _ rhs: MetadataSidecar?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (lhs?, rhs?): return samePersistedRecord(lhs, rhs)
        default: return false
        }
    }

    private nonisolated static func replayConflict() -> MetadataSidecarReplayConflict {
        MetadataSidecarReplayConflict()
    }

    private nonisolated static func eventPayload(_ entry: MetadataHistoryEntry) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(entry)
    }

    private nonisolated static func persistedMetadataEqual(_ lhs: IPTCMetadata, _ rhs: IPTCMetadata) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(lhs)) == (try? encoder.encode(rhs))
    }

    private nonisolated static func replaying(
        _ request: MetadataSidecarReplayRequest, onto current: MetadataSidecar?
    ) throws -> MetadataSidecar {
        guard request.sidecar.pendingChanges, let witness = request.changes.last,
              request.changes.allSatisfy({ $0.persistentEventID != nil }),
              Set(request.changes.map(historyStorageIdentity)).count == request.changes.count else {
            throw replayConflict()
        }
        let known = current?.history ?? []
        for event in request.changes + request.baselineHistory {
            if let matching = known.first(where: { historyStorageIdentity($0) == historyStorageIdentity(event) }),
               eventPayload(matching) != eventPayload(event) { throw replayConflict() }
        }
        if known.contains(where: { eventPayload($0) == eventPayload(witness) }), let current {
            return current
        }
        guard !request.receipt.hasCommitted,
              !request.changes.contains(where: { event in known.contains { eventPayload($0) == eventPayload(event) } }) else {
            throw replayConflict()
        }
        if let current {
            if let anchor = request.baselineHistory.last {
                guard known.contains(where: { eventPayload($0) == eventPayload(anchor) }) else { throw replayConflict() }
            } else {
                guard current.history.isEmpty, persistedMetadataEqual(current.metadata, request.baselineMetadata) else {
                    throw replayConflict()
                }
            }
        } else if request.baselineRecordExisted || !request.baselineHistory.isEmpty {
            throw replayConflict()
        }
        // An older timestamp could later sort ahead of its own anchor and be trimmed while the
        // anchor survives. Refuse that ambiguous chronology instead of resurrecting an old edit.
        if let latestBaseline = request.baselineHistory.map(\.timestamp).max(),
           request.changes.contains(where: { $0.timestamp < latestBaseline }) { throw replayConflict() }
        var intended = request.baselineMetadata
        for event in request.changes {
            if !event.apply(to: &intended), !applyNonReplayableChange(event, from: request.sidecar.metadata, to: &intended) {
                throw replayConflict()
            }
        }
        guard persistedMetadataEqual(intended, request.sidecar.metadata) else { throw replayConflict() }
        let requestedFields = Set(request.changes.map(\.fieldName))
        let actualChanges = MetadataHistoryEntry.changes(from: request.baselineMetadata,
            to: request.sidecar.metadata, timestamp: request.sidecar.lastModified)
        guard Set(actualChanges.map(\.fieldName)) == requestedFields else { throw replayConflict() }
        if let current {
            let independentFields = Set(MetadataHistoryEntry.changes(from: request.baselineMetadata,
                to: current.metadata, timestamp: current.lastModified).map(\.fieldName))
            guard requestedFields.isDisjoint(with: independentFields) else { throw replayConflict() }
        }
        var metadata = current?.metadata ?? request.baselineMetadata
        for event in request.changes {
            if !event.apply(to: &metadata), !applyNonReplayableChange(event, from: request.sidecar.metadata, to: &metadata) {
                throw replayConflict()
            }
        }
        var history = known + request.changes
        history.trimToHistoryLimit()
        let modifiedKeys = Set(request.changes.compactMap { $0.fieldID?.rawValue })
        let mergedProvenance = MetadataVariableProvenance.merged(
            existing: current?.variableProvenance,
            incoming: request.sidecar.variableProvenance,
            modifiedFieldKeys: modifiedKeys,
            resultingMetadata: metadata
        )
        return MetadataSidecar(sourceFile: request.sidecar.sourceFile,
            lastModified: request.sidecar.lastModified, pendingChanges: true, metadata: metadata,
            imageMetadataSnapshot: current == nil ? request.sidecar.imageMetadataSnapshot : current?.imageMetadataSnapshot,
            history: history, orientationDraft: current?.orientationDraft,
            variableProvenance: mergedProvenance)
    }

    /// Compare-and-replace an explicitly restored editorial draft, then mirror that exact record
    /// to XMP under the same photo lock. Never replay later history deltas onto the restore target.
    /// A committed JSON record is returned even if cancellation or XMP failure follows it.
    @MetadataSidecarFilesystemActor
    func restoreSidecarAndMirrorXMP(
        _ request: MetadataSidecarRestoreRequest,
        beforeJSONCommit: @escaping @Sendable () throws -> Void = {},
        afterJSONCommit: @escaping @Sendable () throws -> Void = {},
        beforeXMPCommit: @escaping @Sendable () throws -> Void = {},
        afterXMPCommit: @escaping @Sendable () throws -> Void = {}
    ) async -> MetadataSidecarPersistenceResult {
        guard !Task.isCancelled else {
            return MetadataSidecarPersistenceResult(installedSidecar: nil, wroteXMPSidecar: false,
                wasCancelled: true, failure: nil)
        }
        return await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: request.imageURL)) { @MetadataSidecarFilesystemActor in
            var installed: MetadataSidecar?
            var didCommitJSON = false
            let xmpReceipt = MetadataSidecarXMPCommitReceipt()
            var stage = MetadataSidecarPersistenceResult.FailureStage.metadataSidecar
            do {
                try Task.checkCancellation()
                let filename = request.imageURL.lastPathComponent
                guard request.expectedSidecar.sourceFile == filename,
                      request.sidecar.sourceFile == filename,
                      request.sidecar.pendingChanges,
                      request.sidecar.imageMetadataSnapshot == request.expectedSidecar.imageMetadataSnapshot else {
                    throw CocoaError(.fileWriteInvalidFileName)
                }
                let tokens = try self.contentTokens(for: request.imageURL, in: request.folderURL)
                let records = try self.ownedRecords(for: request.imageURL, in: request.folderURL)
                guard let current = records.first,
                      Self.samePersistedRecord(current, request.expectedSidecar) else {
                    throw CocoaError(.fileWriteFileExists, userInfo: [NSLocalizedDescriptionKey:
                        String(localized: "The metadata draft changed before restore. Reload the photo and choose the history point again.")])
                }
                let xmpService = XMPSidecarService()
                let xmpURL = xmpService.sidecarURL(for: request.imageURL)
                let xmpData = try self.xmpBytes(for: request.imageURL)
                let xmpMetadata = PhotoSidecarOwnership.applyingDevelopOwnership(xmpData.flatMap {
                    xmpService.loadSidecar(fromData: $0, imageAspect: { ImagePixelAspect.aspect(at: request.imageURL) })
                }, for: request.imageURL)
                guard (xmpData == nil || xmpMetadata != nil),
                      request.expectedXMPSnapshot.map({ $0.data == xmpData }) ?? (xmpMetadata == request.expectedXMPMetadata) else {
                    throw DescriptiveMetadataWriteError.staleXMPSidecar(xmpURL)
                }
                try beforeJSONCommit()
                try Task.checkCancellation()
                guard try self.contentTokens(for: request.imageURL, in: request.folderURL) == tokens else {
                    throw CocoaError(.fileWriteFileExists, userInfo: [NSLocalizedDescriptionKey:
                        String(localized: "The metadata draft changed while restore was prepared. Reload the photo before retrying.")])
                }
                if Self.samePersistedRecord(current, request.sidecar) {
                    installed = current
                } else {
                    let saved = try self.saveSidecar(request.sidecar, for: request.imageURL, in: request.folderURL)
                    didCommitJSON = true
                    try afterJSONCommit()
                    let readBack = self.loadSidecar(for: request.imageURL, in: request.folderURL)
                    guard let readBack, Self.samePersistedRecord(readBack, saved) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    installed = readBack
                }
                let authoritativeTokens = try self.contentTokens(for: request.imageURL, in: request.folderURL)
                stage = .xmpSidecar
                try Task.checkCancellation()
                try beforeXMPCommit()
                guard try self.contentTokens(for: request.imageURL, in: request.folderURL) == authoritativeTokens else {
                    throw self.ownershipChanged(request.imageURL)
                }
                try await xmpService.restoreDescriptiveMetadataInHeldTransaction(
                    request.sidecar.metadata, for: request.imageURL,
                    expectedSnapshot: XMPSidecarWriteSnapshot(data: xmpData),
                    onInstalled: { xmpReceipt.record($0) }
                )
                try afterXMPCommit()
                guard let verifiedXMP = xmpReceipt.snapshot,
                      try self.xmpBytes(for: request.imageURL) == verifiedXMP.data,
                      try self.contentTokens(for: request.imageURL, in: request.folderURL) == authoritativeTokens else {
                    throw DescriptiveMetadataWriteError.staleXMPSidecar(xmpURL)
                }
                return MetadataSidecarPersistenceResult(installedSidecar: installed,
                    wroteXMPSidecar: true, wasCancelled: false, failure: nil,
                    writtenXMPSnapshot: verifiedXMP)
            } catch is CancellationError {
                return MetadataSidecarPersistenceResult(installedSidecar: installed,
                    wroteXMPSidecar: xmpReceipt.snapshot != nil, wasCancelled: true, failure: nil,
                    committedButUnverifiedSidecarURL: didCommitJSON && installed == nil
                        ? self.sidecarFileURL(for: request.imageURL, in: request.folderURL) : nil)
            } catch {
                return MetadataSidecarPersistenceResult(installedSidecar: installed,
                    wroteXMPSidecar: xmpReceipt.snapshot != nil, wasCancelled: false,
                    failure: .init(stage: stage, message: error.localizedDescription),
                    committedButUnverifiedSidecarURL: didCommitJSON && installed == nil
                        ? self.sidecarFileURL(for: request.imageURL, in: request.folderURL) : nil)
            }
        }
    }

    /// Serializes an intentional history replacement. The latest metadata record remains
    /// authoritative so clearing history cannot erase a face/caption mutation that reached the
    /// shared boundary first.
    @MetadataSidecarFilesystemActor
    func saveSidecarReplacingHistorySerialized(
        _ sidecar: MetadataSidecar,
        for imageURL: URL,
        in folderURL: URL,
        beforeRevisionCheck: @escaping @Sendable (Int) -> Void = { _ in }
    ) async throws -> MetadataSidecar {
        try requireIncomingOwner(sidecar, imageURL: imageURL)
        return try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            for attempt in 0..<4 {
                let sourceTokens = try self.contentTokens(for: imageURL, in: folderURL)
                let current = try self.loadOwnedSidecarForMutation(for: imageURL, in: folderURL)
                var replacement = current ?? sidecar
                replacement.history = sidecar.history

                beforeRevisionCheck(attempt)
                await Task.yield()
                guard try self.contentTokens(for: imageURL, in: folderURL) == sourceTokens else {
                    continue
                }

                try self.saveSidecar(replacement, for: imageURL, in: folderURL)
                guard let readBack = self.loadSidecar(for: imageURL, in: folderURL),
                      Self.samePersistedRecord(readBack, replacement)
                else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                return readBack
            }
            throw CocoaError(.fileWriteFileExists, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "The metadata sidecar kept changing while the edit was being saved.")
            ])
        }
    }

    /// Exact bytes captured before a file write. Cleanup consumes this evidence under the
    /// photo lock, so a sidecar saved while the image writer was running survives.
    nonisolated struct WriteCleanupSnapshot: Sendable {
        let imageURL: URL
        let folderURL: URL
        fileprivate let tokens: [Data?]
        fileprivate let matchesEditor: Bool
    }

    @MetadataSidecarFilesystemActor
    func captureWriteCleanupSnapshot(
        for imageURL: URL,
        in folderURL: URL,
        expected: MetadataSidecar? = nil,
        editorRecord: MetadataSidecar? = nil,
        requiresEditorMatch: Bool = false,
        beforeRead: @escaping @Sendable () throws -> Void = {}
    ) async throws -> WriteCleanupSnapshot {
        try Task.checkCancellation()
        return try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            try beforeRead()
            let tokens = try self.contentTokens(for: imageURL, in: folderURL)
            let records = try self.ownedRecords(for: imageURL, in: folderURL)
            if records.first?.orientationDraft != nil { throw PendingOrientationWriteError() }
            if let expected {
                guard let current = records.first, Self.samePersistedRecord(current, expected) else {
                    throw CocoaError(.fileWriteFileExists, userInfo: [
                        NSLocalizedDescriptionKey: String(localized: "Pending metadata changed before the file write. Try again.")
                    ])
                }
            }
            let matchesEditor = records.allSatisfy { current in
                guard let editorRecord else { return !requiresEditorMatch }
                var intended = current
                intended.metadata = editorRecord.metadata
                intended.history = editorRecord.history
                return Self.samePersistedRecord(current, intended)
            }
            return WriteCleanupSnapshot(
                imageURL: imageURL, folderURL: folderURL, tokens: tokens, matchesEditor: matchesEditor
            )
        }
    }

    /// Returns false when a later sidecar revision must be retained. No retry may adopt
    /// that revision: the image write only committed the originally captured metadata.
    @MetadataSidecarFilesystemActor
    func deleteSidecarAfterWriteSerialized(
        _ snapshot: WriteCleanupSnapshot,
        beforeRevisionCheck: @escaping @Sendable () throws -> Void = {}
    ) async throws -> Bool {
        try Task.checkCancellation()
        return try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: snapshot.imageURL)) { @MetadataSidecarFilesystemActor in
            try beforeRevisionCheck()
            guard snapshot.matchesEditor,
                  (try? self.contentTokens(for: snapshot.imageURL, in: snapshot.folderURL)) == snapshot.tokens else {
                return false
            }
            let carriers = try self.carrierSnapshots(
                for: snapshot.imageURL,
                in: snapshot.folderURL
            ).filter(\.isOwned)
            if carriers.contains(where: { Self.hasOpaqueTopLevelFields(in: $0.data) }) {
                guard var retained = try self.loadOwnedSidecarForMutation(
                    for: snapshot.imageURL,
                    in: snapshot.folderURL
                ) else { return false }
                retained.pendingChanges = false
                retained.imageMetadataSnapshot = retained.metadata
                retained.history = []
                retained.orientationDraft = nil
                _ = try self.saveSidecar(
                    retained,
                    for: snapshot.imageURL,
                    in: snapshot.folderURL,
                    orientationMutation: .replace(expected: nil, with: nil)
                )
                return true
            }
            try self.deleteSidecar(for: snapshot.imageURL, in: snapshot.folderURL)
            return true
        }
    }

    // MARK: - Delete

    /// Refresh cleanup must recheck eligibility under the same photo lock as history saves.
    /// Inspect both naming generations before removing either, and leave unreadable/newer-schema
    /// documents in place. Once admitted, the transaction follows the coordinator's existing
    /// run-to-completion contract; cancellation can only prevent entry.
    @MetadataSidecarFilesystemActor
    func deleteUnneededSidecarSerialized(
        for imageURL: URL,
        in folderURL: URL,
        beforeRevisionCheck: @escaping @Sendable (Int) -> Void = { _ in }
    ) async throws -> Bool {
        try Task.checkCancellation()
        return try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            for attempt in 0..<4 {
                guard let tokens = try? self.contentTokens(for: imageURL, in: folderURL) else { return false }
                guard tokens.contains(where: { $0 != nil }) else { return false }
                guard let records = try? self.ownedRecords(for: imageURL, in: folderURL), !records.isEmpty else { return false }
                for record in records {
                    guard !record.pendingChanges, record.history.isEmpty else { return false }
                }
                guard let carriers = try? self.carrierSnapshots(for: imageURL, in: folderURL)
                    .filter(\.isOwned),
                      !carriers.contains(where: { Self.hasOpaqueTopLevelFields(in: $0.data) }) else {
                    return false
                }
                beforeRevisionCheck(attempt)
                await Task.yield()
                guard (try? self.contentTokens(for: imageURL, in: folderURL)) == tokens else {
                    continue
                }
                try self.deleteSidecar(for: imageURL, in: folderURL)
                return true
            }
            throw CocoaError(.fileWriteFileExists, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "The metadata sidecar kept changing while cleanup was being prepared.")
            ])
        }
    }

    /// Explicit user discard is serialized with photo writes. Unlike refresh cleanup it
    /// intentionally removes pending edits/history. Cancellation prevents admission only.
    @MetadataSidecarFilesystemActor
    func deleteSidecarSerialized(
        for imageURL: URL,
        in folderURL: URL,
        beforeDelete: @escaping @Sendable () throws -> Void = {}
    ) async throws {
        try Task.checkCancellation()
        try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            try beforeDelete()
            try self.deleteSidecar(for: imageURL, in: folderURL)
        }
    }

    nonisolated func deleteSidecar(for imageURL: URL, in folderURL: URL) throws {
        defer { MetadataSidecarWriteJournal.shared.noteWrite(imageURL) }
        let snapshots = try carrierSnapshots(for: imageURL, in: folderURL)
        let owned = snapshots.filter(\.isOwned)
        _ = try decodeOwnedRecords(owned)
        // Complete validation precedes the first removal; never discard an unrelated legacy
        // document or an unreadable/newer owned record while clearing this photo's draft.
        guard try snapshots == carrierSnapshots(for: imageURL, in: folderURL) else { throw ownershipChanged(imageURL) }
        for carrier in owned {
            try requireRegularFile(carrier.url)
            guard try Data(contentsOf: carrier.url) == carrier.data else { throw ownershipChanged(carrier.url) }
            try FileManager.default.removeItem(at: carrier.url)
        }
    }

    @MetadataSidecarFilesystemActor
    func deleteAllSidecarsSerialized(
        in folderURL: URL,
        beforeDelete: @escaping @Sendable () throws -> Void = {}
    ) async throws {
        try Task.checkCancellation()
        let folderKey = folderURL.resolvingSymlinksInPath().path.lowercased()
        try await MetadataIOCoordinator.shared.withFolderLock(folderKey) { @MetadataSidecarFilesystemActor in
            try beforeDelete()
            try self.deleteAllSidecars(in: folderURL)
        }
    }

    nonisolated func deleteAllSidecars(in folderURL: URL) throws {
        defer { MetadataSidecarWriteJournal.shared.noteWriteAll() }
        let dir = sidecarDirectory(for: folderURL)
        if try entryExists(dir) {
            try requireMetadataDirectory(in: folderURL)
            try FileManager.default.removeItem(at: dir)
        }
    }

    func renameSidecar(from oldImageURL: URL, to newImageURL: URL, in folderURL: URL) throws {
        guard oldImageURL.standardizedFileURL != newImageURL.standardizedFileURL else { return }
        defer { MetadataSidecarWriteJournal.shared.noteWrite(oldImageURL, newImageURL) }
        let snapshots = try carrierSnapshots(for: oldImageURL, in: folderURL)
        let owned = snapshots.filter(\.isOwned)
        guard !owned.isEmpty else { return }
        try copySidecarsPreservingOpaqueFields(for: oldImageURL, to: newImageURL, in: folderURL)
        guard try snapshots == carrierSnapshots(for: oldImageURL, in: folderURL) else { throw ownershipChanged(oldImageURL) }
        for carrier in owned {
            try requireRegularFile(carrier.url)
            guard try Data(contentsOf: carrier.url) == carrier.data else { throw ownershipChanged(carrier.url) }
            try FileManager.default.removeItem(at: carrier.url)
        }
    }

    nonisolated func moveSidecar(for imageURL: URL, from sourceFolderURL: URL, to destinationFolderURL: URL) throws {
        defer { MetadataSidecarWriteJournal.shared.noteWrite(imageURL) }
        let fm = FileManager.default
        let sourceURLs = try ownedRelocationSources(for: imageURL, in: sourceFolderURL)
        guard !sourceURLs.isEmpty else { return }
        let legacyURL = legacySidecarFileURL(for: imageURL, in: sourceFolderURL)
        let keepLegacy = try PhotoSidecarOwnership.hasSurvivingStemSibling(of: imageURL, in: sourceFolderURL)

        let destinationDirectory = sidecarDirectory(for: destinationFolderURL)
        try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let destinationURL = sidecarFileURL(for: imageURL, in: destinationFolderURL)

        for candidate in relocationDestinationURLs(for: imageURL, in: destinationFolderURL)
            where fm.fileExists(atPath: candidate.path) {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: candidate.path])
        }
        if let first = sourceURLs.first {
            if first == legacyURL && keepLegacy {
                try PhotoSidecarOwnership.copyPreservingSource(from: first, to: destinationURL)
            } else {
                try fm.moveItem(at: first, to: destinationURL)
            }
        }
        for extra in sourceURLs.dropFirst() {
            if extra == legacyURL && keepLegacy { continue }
            do {
                try fm.removeItem(at: extra)
            } catch {
                sidecarLogger.warning("Failed to remove extra sidecar \(extra.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    /// Reserve both supported carrier names even when the source has no sidecar, so a
    /// moved photo cannot adopt unrelated metadata already at its destination.
    nonisolated func relocationDestinationURLs(for imageURL: URL, in folderURL: URL) -> [URL] {
        sidecarCandidateURLs(for: imageURL, in: folderURL)
    }

    private nonisolated func ownedRelocationSources(for imageURL: URL, in folderURL: URL) throws -> [URL] {
        let legacy = legacySidecarFileURL(for: imageURL, in: folderURL)
        return try sidecarCandidateURLs(for: imageURL, in: folderURL).filter { candidate in
            guard FileManager.default.fileExists(atPath: candidate.path) else { return false }
            if candidate != legacy { return true }
            return try PhotoSidecarOwnership.legacyRecordBelongsToImage(
                at: candidate, imageURL: imageURL
            )
        }
    }

    /// Moves a sidecar while allowing the image filename to change. The JSON's
    /// `sourceFile` value must follow the destination filename or bulk sidecar
    /// loading will continue to associate it with the old image URL.
    nonisolated func relocateSidecar(
        for sourceImageURL: URL,
        to destinationImageURL: URL,
        from sourceFolderURL: URL,
        to destinationFolderURL: URL
    ) throws {
        defer { MetadataSidecarWriteJournal.shared.noteWrite(sourceImageURL, destinationImageURL) }
        let fm = FileManager.default
        let sourceURLs = try ownedRelocationSources(for: sourceImageURL, in: sourceFolderURL)
        guard let sourceURL = sourceURLs.first else { return }
        let legacyURL = legacySidecarFileURL(for: sourceImageURL, in: sourceFolderURL)
        let keepLegacy = try PhotoSidecarOwnership.hasSurvivingStemSibling(of: sourceImageURL, in: sourceFolderURL)

        let sourceData = try Data(contentsOf: sourceURL)
        let destinationData = Self.updatingSourceFile(
            in: sourceData,
            to: destinationImageURL.lastPathComponent,
            sourceURL: sourceURL
        )
        let destinationDirectory = sidecarDirectory(for: destinationFolderURL)
        try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let destinationURL = sidecarFileURL(for: destinationImageURL, in: destinationFolderURL)
        for candidate in relocationDestinationURLs(for: destinationImageURL, in: destinationFolderURL)
            where fm.fileExists(atPath: candidate.path) {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: candidate.path])
        }
        // Install an already complete file without replacing a destination that arrived
        // after preflight. Atomic Data writes alone are allowed to overwrite that file.
        let stagingURL = destinationDirectory.appendingPathComponent(".relocate-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: stagingURL) }
        try destinationData.write(to: stagingURL, options: .atomic)
        try fm.moveItem(at: stagingURL, to: destinationURL)

        // The destination is safely on disk before any source artifact is removed.
        // A legacy duplicate may coexist with the current sidecar, so clean up both.
        for oldURL in sourceURLs {
            if oldURL == legacyURL && keepLegacy { continue }
            do {
                try fm.removeItem(at: oldURL)
            } catch {
                sidecarLogger.warning("Failed to remove relocated sidecar \(oldURL.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private nonisolated static func updatingSourceFile(
        in data: Data,
        to filename: String,
        sourceURL: URL
    ) -> Data {
        guard var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // Preserve an unreadable sidecar with the rejected image. Normal loading
            // will quarantine it as corrupt, while the original bytes remain recoverable.
            sidecarLogger.warning("Relocating unreadable sidecar \(sourceURL.lastPathComponent, privacy: .private(mask: .hash)) without rewriting sourceFile")
            return data
        }
        object["sourceFile"] = filename
        guard let updated = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys]
        ) else {
            sidecarLogger.warning("Could not rewrite sourceFile in \(sourceURL.lastPathComponent, privacy: .private(mask: .hash)); preserving original data")
            return data
        }
        return updated
    }

    /// Overlay unknown extension fields from a same-schema sidecar onto freshly encoded data.
    /// Known keys are intentionally not merged: if the current model omits a known optional key,
    /// that represents an explicit clear and the old value must stay removed.
    private nonisolated static func preservingUnknownFields(
        from existingData: Data,
        in encodedData: Data
    ) -> Data {
        guard let existing = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any],
              var encoded = try? JSONSerialization.jsonObject(with: encodedData) as? [String: Any]
        else {
            return encodedData
        }

        for (key, value) in existing where !MetadataSidecar.persistedJSONFieldNames.contains(key) {
            encoded[key] = value
        }
        preserveUnknownMetadataFields(key: "metadata", from: existing, in: &encoded)
        preserveUnknownMetadataFields(key: "imageMetadataSnapshot", from: existing, in: &encoded)
        preserveUnknownHistoryFields(from: existing, in: &encoded)

        return (try? JSONSerialization.data(
            withJSONObject: encoded,
            options: [.prettyPrinted, .sortedKeys]
        )) ?? encodedData
    }

    private nonisolated static func hasOpaqueTopLevelFields(in data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return true
        }
        return object.keys.contains { !MetadataSidecar.persistedJSONFieldNames.contains($0) }
    }

    /// Internal field-write evidence; callers already hold the photo transaction lock.
    nonisolated func fieldMutationTokens(for imageURL: URL, in folderURL: URL) throws -> [Data?] {
        try contentTokens(for: imageURL, in: folderURL)
    }
    nonisolated func fieldMutationRecordsEqual(_ lhs: MetadataSidecar, _ rhs: MetadataSidecar) -> Bool {
        Self.samePersistedRecord(lhs, rhs)
    }

    private nonisolated func contentTokens(for imageURL: URL, in folderURL: URL) throws -> [Data?] {
        let snapshots = try carrierSnapshots(for: imageURL, in: folderURL)
        return sidecarCandidateURLs(for: imageURL, in: folderURL).map { url in
            snapshots.first(where: { $0.url == url })?.data
        }
    }

    private nonisolated static func mergingHistory(
        _ incoming: MetadataSidecar,
        onto current: MetadataSidecar?
    ) -> MetadataSidecar {
        guard let current else { return incoming }

        var known = Set(current.history.map(Self.historyStorageIdentity))
        let newEntries = Self.stableHistoryOrder(incoming.history.filter {
            known.insert(Self.historyStorageIdentity($0)).inserted
        })

        // Callers that do not provide a history delta retain the established whole-record save
        // contract. Transactional editor workflows always provide entries for their changed fields.
        var metadata = newEntries.isEmpty ? incoming.metadata : current.metadata
        for entry in newEntries {
            guard !entry.apply(to: &metadata) else { continue }
            // Summarized/redacted values are intentionally absent from history. Copy only the
            // field named by the delta from the captured incoming record so an unrelated field
            // that changed while this draft was queued remains authoritative.
            _ = Self.applyNonReplayableChange(entry, from: incoming.metadata, to: &metadata)
        }

        // Legacy records can contain distinct same-second events with the same derived id.
        // Preserve their order and contents; only an actual persistent event identity (or an
        // identical legacy payload) makes an incoming replay redundant.
        var history = Self.stableHistoryOrder(current.history + newEntries)
        history.trimToHistoryLimit()

        let modifiedKeys = Set(newEntries.compactMap { $0.fieldID?.rawValue })
        let mergedProvenance = MetadataVariableProvenance.merged(
            existing: current.variableProvenance,
            incoming: incoming.variableProvenance,
            modifiedFieldKeys: modifiedKeys,
            resultingMetadata: metadata
        )

        return MetadataSidecar(
            sourceFile: incoming.sourceFile,
            lastModified: max(current.lastModified, incoming.lastModified),
            pendingChanges: incoming.pendingChanges,
            metadata: metadata,
            imageMetadataSnapshot: incoming.imageMetadataSnapshot ?? current.imageMetadataSnapshot,
            history: history, orientationDraft: current.orientationDraft,
            variableProvenance: mergedProvenance
        )
    }

    private nonisolated static func historyStorageIdentity(_ entry: MetadataHistoryEntry) -> String {
        if let id = entry.persistentEventID { return "event:\(id)" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return "legacy:" + ((try? encoder.encode(entry))?.base64EncodedString() ?? entry.id)
    }

    private nonisolated static func stableHistoryOrder(_ entries: [MetadataHistoryEntry]) -> [MetadataHistoryEntry] {
        entries.enumerated().sorted {
            if $0.element.timestamp != $1.element.timestamp { return $0.element.timestamp < $1.element.timestamp }
            return $0.offset < $1.offset
        }.map(\.element)
    }

    private nonisolated static func preserveUnknownHistoryFields(
        from existing: [String: Any], in encoded: inout [String: Any]
    ) {
        guard let oldEvents = existing["history"] as? [[String: Any]],
              var newEvents = encoded["history"] as? [[String: Any]] else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        func identity(_ graph: [String: Any]) -> String? {
            guard let data = try? JSONSerialization.data(withJSONObject: graph),
                  let entry = try? decoder.decode(MetadataHistoryEntry.self, from: data) else { return nil }
            return historyStorageIdentity(entry)
        }
        var previous: [String: [[String: Any]]] = [:]
        for graph in oldEvents {
            guard let key = identity(graph) else { continue }
            previous[key, default: []].append(graph)
        }
        let known = Set(["eventID", "timestamp", "fieldID", "fieldName", "oldValue", "newValue",
                         "oldValueSummary", "newValueSummary", "valueStorage"])
        for index in newEvents.indices {
            guard let key = identity(newEvents[index]), var candidates = previous[key], !candidates.isEmpty else { continue }
            let old = candidates.removeFirst()
            previous[key] = candidates
            for (field, value) in old where !known.contains(field) { newEvents[index][field] = value }
        }
        encoded["history"] = newEvents
    }

    private nonisolated static func applyNonReplayableChange(
        _ entry: MetadataHistoryEntry,
        from incoming: IPTCMetadata,
        to metadata: inout IPTCMetadata
    ) -> Bool {
        if let fieldID = entry.fieldID {
            fieldID.setHistoryValue(fieldID.historyValue(in: incoming), in: &metadata)
            return true
        }

        switch entry.fieldName {
        case "Localized Titles":
            metadata.localizedTitles = incoming.localizedTitles
        case "Creator Contact Information":
            metadata.creatorContactInfo = incoming.creatorContactInfo
        case "Location Created":
            metadata.locationsCreated = incoming.locationsCreated
        case "Location Shown":
            metadata.locationsShown = incoming.locationsShown
        case "GPS", "GPS Coordinates":
            metadata.latitude = incoming.latitude
            metadata.longitude = incoming.longitude
        default:
            // Audit-only and unknown future events do not authorize replacing a complete
            // metadata record. Their history is retained while the latest record stays intact.
            return false
        }
        return true
    }

    private nonisolated static func samePersistedRecord(
        _ lhs: MetadataSidecar,
        _ rhs: MetadataSidecar
    ) -> Bool {
        // saveSidecar refreshes lastModified. Compare the deterministic encoded payload after
        // normalizing that installation timestamp.
        var left = lhs
        var right = rhs
        left.lastModified = .distantPast
        right.lastModified = .distantPast
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(left)) == (try? encoder.encode(right))
    }

    private nonisolated static func preserveUnknownMetadataFields(
        key: String,
        from existingSidecar: [String: Any],
        in encodedSidecar: inout [String: Any]
    ) {
        guard let existingMetadata = existingSidecar[key] as? [String: Any],
              var encodedMetadata = encodedSidecar[key] as? [String: Any]
        else {
            return
        }
        for (field, value) in existingMetadata
            where !IPTCMetadata.persistedJSONFieldNames.contains(field) {
            encodedMetadata[field] = value
        }
        encodedSidecar[key] = encodedMetadata
    }
}

private extension EditorialJSONSchemaError {
    var isNewerSchema: Bool {
        if case .newerSchemaRequiresReadOnly = self { return true }
        return false
    }
}

/// Immutable input for the two-artifact metadata save used by the single-image XMP workflow.
/// Keeping the complete snapshot in one value prevents a selection change on the main actor from
/// redirecting either half of the persistence operation to a different photo.
private nonisolated final class MetadataSidecarXMPCommitReceipt: @unchecked Sendable {
    private let lock = NSLock()
    private var value: XMPSidecarWriteSnapshot?
    var snapshot: XMPSidecarWriteSnapshot? { lock.withLock { value } }
    func record(_ snapshot: XMPSidecarWriteSnapshot) { lock.withLock { value = snapshot } }
}

nonisolated final class MetadataSidecarReplayReceipt: @unchecked Sendable {
    private let lock = NSLock()
    private var committed = false
    private var installedRecord: MetadataSidecar?
    var committedRecord: MetadataSidecar? { lock.withLock { installedRecord } }
    private var invalidatedCreation = false
    private var completedCreationMirror = false
    private var installedCreationXMP: Data?
    private var verifiedXMP: XMPSidecarWriteSnapshot?
    private var verifiedRecord: MetadataSidecar?
    var verifiedSidecar: MetadataSidecar? { lock.withLock { verifiedRecord } }
    var verifiedXMPSnapshot: XMPSidecarWriteSnapshot? { lock.withLock { verifiedXMP } }
    func markVerifiedXMP(_ value: XMPSidecarWriteSnapshot, record: MetadataSidecar? = nil) {
        lock.withLock { verifiedXMP = value; verifiedRecord = record }
    }
    var creationMirrorCompleted: Bool { lock.withLock { completedCreationMirror } }
    var creationInstalledXMPData: Data? { lock.withLock { installedCreationXMP } }
    func markCreationMirrorInstalled(_ data: Data?) { lock.withLock { installedCreationXMP = data } }
    func markCreationMirrorCompleted() { lock.withLock { completedCreationMirror = true } }
    var creationEvidenceInvalidated: Bool { lock.withLock { invalidatedCreation } }
    func markCreationEvidenceInvalidated() { lock.withLock { invalidatedCreation = true } }
    var hasCommitted: Bool { lock.withLock { committed } }
    func markCommitted(_ record: MetadataSidecar? = nil) {
        lock.withLock { committed = true; if let record { installedRecord = record } }
    }
}

/// Physical and companion evidence captured before the first editorial JSON record exists.
nonisolated struct MetadataSidecarReplayCreationEvidence: Codable, Sendable {
    let sourceRevision: SourceImageRevision
    let xmpData: Data?
}

nonisolated struct MetadataSidecarReplayRequest: Sendable {
    let sidecar: MetadataSidecar
    let baselineMetadata: IPTCMetadata
    let baselineHistory: [MetadataHistoryEntry]
    let baselineRecordExisted: Bool
    let changes: [MetadataHistoryEntry]
    let imageURL: URL
    let folderURL: URL
    let receipt: MetadataSidecarReplayReceipt
    let creationEvidence: MetadataSidecarReplayCreationEvidence?

    init(sidecar: MetadataSidecar, baselineMetadata: IPTCMetadata,
         baselineHistory: [MetadataHistoryEntry], baselineRecordExisted: Bool, changes: [MetadataHistoryEntry],
         imageURL: URL, folderURL: URL, receipt: MetadataSidecarReplayReceipt = .init(),
         creationEvidence: MetadataSidecarReplayCreationEvidence? = nil) {
        self.sidecar = sidecar
        self.baselineMetadata = baselineMetadata
        self.baselineHistory = baselineHistory
        self.baselineRecordExisted = baselineRecordExisted
        self.changes = changes
        self.imageURL = imageURL
        self.folderURL = folderURL
        self.receipt = receipt
        self.creationEvidence = creationEvidence
    }
}

nonisolated struct MetadataSidecarRestoreRequest: Sendable {
    let sidecar: MetadataSidecar
    let expectedSidecar: MetadataSidecar
    let expectedXMPMetadata: IPTCMetadata?
    let imageURL: URL
    let folderURL: URL
    let expectedXMPSnapshot: XMPSidecarWriteSnapshot?
    init(sidecar: MetadataSidecar, expectedSidecar: MetadataSidecar,
         expectedXMPMetadata: IPTCMetadata?, imageURL: URL, folderURL: URL,
         expectedXMPSnapshot: XMPSidecarWriteSnapshot? = nil) {
        self.sidecar = sidecar; self.expectedSidecar = expectedSidecar
        self.expectedXMPMetadata = expectedXMPMetadata; self.imageURL = imageURL; self.folderURL = folderURL
        self.expectedXMPSnapshot = expectedXMPSnapshot
    }
}

nonisolated struct MetadataSidecarPersistenceRequest: Sendable {
    let sidecar: MetadataSidecar
    let imageURL: URL
    let folderURL: URL
    let mergeWithExistingXMP: Bool

    init(
        sidecar: MetadataSidecar,
        imageURL: URL,
        folderURL: URL,
        mergeWithExistingXMP: Bool = true
    ) {
        self.sidecar = sidecar
        self.imageURL = imageURL
        self.folderURL = folderURL
        self.mergeWithExistingXMP = mergeWithExistingXMP
    }
}

/// The JSON history record is installed before its Adobe-compatible XMP mirror. A failure or
/// cancellation between those commits is therefore partial success, not an all-or-nothing error.
/// The main actor consumes this value without needing to inspect the filesystem again.
nonisolated struct MetadataSidecarReplayConflict: LocalizedError, Sendable {
    var errorDescription: String? {
        String(localized: "This queued caption conflicts with newer saved metadata. Newer metadata was preserved, and the queued edit remains retained. Retrying or reloading alone will not resolve this conflict.")
    }
}

nonisolated struct MetadataSidecarPersistenceResult: Sendable {
    enum FailureStage: String, Sendable {
        case metadataSidecar
        case xmpSidecar
    }

    struct Failure: Sendable, Equatable {
        enum Kind: String, Codable, Sendable { case io, replayConflict }
        let stage: FailureStage
        let message: String
        let kind: Kind
        init(stage: FailureStage, message: String, kind: Kind = .io) {
            self.stage = stage
            self.message = message
            self.kind = kind
        }
    }

    let installedSidecar: MetadataSidecar?
    let wroteXMPSidecar: Bool
    let wasCancelled: Bool
    let failure: Failure?
    let committedButUnverifiedSidecarURL: URL?
    let skippedXMPSidecar: Bool
    let writtenXMPMetadata: IPTCMetadata?
    let writtenXMPSnapshot: XMPSidecarWriteSnapshot?

    init(installedSidecar: MetadataSidecar?, wroteXMPSidecar: Bool, wasCancelled: Bool,
         failure: Failure?, committedButUnverifiedSidecarURL: URL? = nil, skippedXMPSidecar: Bool = false,
         writtenXMPMetadata: IPTCMetadata? = nil, writtenXMPSnapshot: XMPSidecarWriteSnapshot? = nil) {
        self.installedSidecar = installedSidecar
        self.wroteXMPSidecar = wroteXMPSidecar
        self.wasCancelled = wasCancelled
        self.failure = failure
        self.committedButUnverifiedSidecarURL = committedButUnverifiedSidecarURL
        self.skippedXMPSidecar = skippedXMPSidecar
        self.writtenXMPMetadata = writtenXMPMetadata
        self.writtenXMPSnapshot = writtenXMPSnapshot
    }

    var completed: Bool {
        installedSidecar != nil && (wroteXMPSidecar || skippedXMPSidecar) && !wasCancelled && failure == nil
    }
}

/// Shared worker for bulk reads and admitted JSON/XMP transactions. The per-photo coordinator
/// retains ownership across suspension/revision retries; its admitted task explicitly hops here
/// before touching storage. A custom executor on the orchestrator alone would leave nonisolated
/// async helpers running their blocking reads and writes on the cooperative pool.
@globalActor
actor MetadataSidecarFilesystemActor {
    static let shared = MetadataSidecarFilesystemActor()

    nonisolated let filesystemQueue = DispatchSerialQueue(
        label: "com.aagedal.photo-agent.metadata-sidecar.filesystem", qos: .utility
    )
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }
}

/// Off-main orchestration for the metadata JSON + XMP transaction. Each artifact retains the
/// existing per-photo `MetadataIOCoordinator` serialization and atomic-install behavior. The
/// actor adds one async boundary for the view model and makes the only partial-commit point
/// observable: JSON history installed, then cancellation/XMP failure before the mirror commits.
actor MetadataSidecarPersistenceService {
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        MetadataSidecarFilesystemActor.shared.filesystemQueue.asUnownedSerialExecutor()
    }

    private let metadataSidecarService: MetadataSidecarService
    private let xmpSidecarService: XMPSidecarService

    init(
        metadataSidecarService: MetadataSidecarService = MetadataSidecarService(),
        xmpSidecarService: XMPSidecarService = XMPSidecarService()
    ) {
        self.metadataSidecarService = metadataSidecarService
        self.xmpSidecarService = xmpSidecarService
    }

    func persistHistoryAndMirrorXMP(
        _ request: MetadataSidecarPersistenceRequest
    ) async -> MetadataSidecarPersistenceResult {
        guard !Task.isCancelled else {
            return MetadataSidecarPersistenceResult(
                installedSidecar: nil,
                wroteXMPSidecar: false,
                wasCancelled: true,
                failure: nil
            )
        }

        let installed: MetadataSidecar
        do {
            installed = try await metadataSidecarService.saveSidecarMergingHistorySerialized(
                request.sidecar,
                for: request.imageURL,
                in: request.folderURL
            )
        } catch is CancellationError {
            return MetadataSidecarPersistenceResult(
                installedSidecar: nil,
                wroteXMPSidecar: false,
                wasCancelled: true,
                failure: nil
            )
        } catch {
            return MetadataSidecarPersistenceResult(
                installedSidecar: nil,
                wroteXMPSidecar: false,
                wasCancelled: false,
                failure: .init(stage: .metadataSidecar, message: error.localizedDescription)
            )
        }

        // A Foundation atomic write that has returned is committed even if cancellation arrived
        // during it. Stop before the next artifact and report that durable partial success.
        guard !Task.isCancelled else {
            return MetadataSidecarPersistenceResult(
                installedSidecar: installed,
                wroteXMPSidecar: false,
                wasCancelled: true,
                failure: nil
            )
        }

        do {
            try await xmpSidecarService.saveSidecarPreservingDevelopSettingsSerialized(
                metadata: installed.metadata,
                for: request.imageURL,
                mergeWithExisting: request.mergeWithExistingXMP
            )
            return MetadataSidecarPersistenceResult(
                installedSidecar: installed,
                wroteXMPSidecar: true,
                wasCancelled: false,
                failure: nil
            )
        } catch is CancellationError {
            return MetadataSidecarPersistenceResult(
                installedSidecar: installed,
                wroteXMPSidecar: false,
                wasCancelled: true,
                failure: nil
            )
        } catch {
            return MetadataSidecarPersistenceResult(
                installedSidecar: installed,
                wroteXMPSidecar: false,
                wasCancelled: false,
                failure: .init(stage: .xmpSidecar, message: error.localizedDescription)
            )
        }
    }
}


nonisolated struct PendingOrientationWriteError: LocalizedError, Sendable {
    var errorDescription: String? {
        String(localized: "This photo has a rotation that hasn't been written to the file yet. Choose Write Pending Rotation, then try again. Your rotation and caption are kept.")
    }
}
