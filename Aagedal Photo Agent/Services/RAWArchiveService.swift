import Foundation
import SwiftMediaMetadata

nonisolated enum RAWArchiveLocationError: LocalizedError {
    case archiveRootNotConfigured
    case sourceOutsideIngestRoot(source: URL, ingestRoot: URL)
    case manualDestinationMissing

    var errorDescription: String? {
        switch self {
        case .archiveRootNotConfigured:
            return String(localized: "Choose a separate Archive root in Settings → Locations before archiving.")
        case .sourceOutsideIngestRoot(let source, let ingestRoot):
            let sourcePath = source.path
            let ingestPath = ingestRoot.path
            return String(localized: "\(sourcePath) is outside the configured main ingest folder (\(ingestPath)). Choose the correct ingest folder in Settings → Locations or use another archive location.")
        case .manualDestinationMissing:
            return String(localized: "No archive destination folder was selected.")
        }
    }
}

nonisolated struct RAWArchiveSecurityScopeAccess: Sendable {
    let start: @Sendable (URL) -> Bool
    let stop: @Sendable (URL) -> Void

    static let system = RAWArchiveSecurityScopeAccess(
        start: { $0.startAccessingSecurityScopedResource() },
        stop: { $0.stopAccessingSecurityScopedResource() }
    )
}

/// Immutable roots captured before a RAW archive batch leaves the UI actor. Duplicate roots are
/// collapsed so a configuration that points both roles at one folder owns only one access claim.
nonisolated struct RAWArchiveSecurityScopeRequest: Equatable, Sendable {
    let requestID: UUID
    let roots: [URL]

    init(
        requestID: UUID = UUID(),
        ingestRoot: URL?,
        archiveRoot: URL?
    ) {
        self.requestID = requestID
        var seenPaths: Set<String> = []
        self.roots = [ingestRoot, archiveRoot].compactMap { root in
            guard let root else { return nil }
            let standardized = root.standardizedFileURL
            guard seenPaths.insert(standardized.path).inserted else { return nil }
            return standardized
        }
    }
}

nonisolated struct RAWArchiveSecurityScopeClaim: Equatable, Sendable {
    let requestID: UUID
    let roots: [URL]
    let startedRoots: [URL]
}

nonisolated enum RAWArchiveSecurityScopeAcquisitionResult: Equatable, Sendable {
    case acquired(RAWArchiveSecurityScopeClaim)
    case cancelledBeforeAccess(requestID: UUID)
    case cancelledAfterAccess(
        requestID: UUID,
        inspectedRootCount: Int,
        releasedStartedRoots: [URL]
    )
}

nonisolated struct RAWArchiveSecurityScopeReleaseEvidence: Equatable, Sendable {
    let requestID: UUID
    let releasedRoots: [URL]
}

/// Serializes file-provider security-scope calls away from MainActor. Claims stay active while
/// rendering runs on its existing executors, then an explicit release returns exact balanced-root
/// evidence. Cancellation during a synchronous acquisition releases every successful prefix.
actor RAWArchiveSecurityScopeService {
    /// Keep synchronous volume access on a retained Dispatch worker while preserving the
    /// caller's task locals, cancellation, and serialized durable-operation boundaries.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    static let shared = RAWArchiveSecurityScopeService()

    private let access: RAWArchiveSecurityScopeAccess
    private let cancellationRequested: @Sendable () -> Bool
    private var activeStartedRoots: [UUID: [URL]] = [:]

    init(
        access: RAWArchiveSecurityScopeAccess = .system,
        cancellationRequested: @escaping @Sendable () -> Bool = { Task.isCancelled },
        filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.raw-archive-security-scope", qos: .utility
        )
    ) {
        self.filesystemQueue = filesystemQueue
        self.access = access
        self.cancellationRequested = cancellationRequested
    }

    func acquire(
        _ request: RAWArchiveSecurityScopeRequest
    ) -> RAWArchiveSecurityScopeAcquisitionResult {
        guard !cancellationRequested() else {
            return .cancelledBeforeAccess(requestID: request.requestID)
        }

        var startedRoots: [URL] = []
        for (index, root) in request.roots.enumerated() {
            if access.start(root) {
                startedRoots.append(root)
            }
            guard !cancellationRequested() else {
                let releasedRoots = releaseStartedRoots(startedRoots)
                return .cancelledAfterAccess(
                    requestID: request.requestID,
                    inspectedRootCount: index + 1,
                    releasedStartedRoots: releasedRoots
                )
            }
        }

        activeStartedRoots[request.requestID] = startedRoots
        return .acquired(RAWArchiveSecurityScopeClaim(
            requestID: request.requestID,
            roots: request.roots,
            startedRoots: startedRoots
        ))
    }

    func release(
        _ claim: RAWArchiveSecurityScopeClaim
    ) -> RAWArchiveSecurityScopeReleaseEvidence {
        let startedRoots = activeStartedRoots.removeValue(forKey: claim.requestID) ?? []
        return RAWArchiveSecurityScopeReleaseEvidence(
            requestID: claim.requestID,
            releasedRoots: releaseStartedRoots(startedRoots)
        )
    }

    private func releaseStartedRoots(_ roots: [URL]) -> [URL] {
        let releasedRoots = Array(roots.reversed())
        for root in releasedRoots {
            access.stop(root)
        }
        return releasedRoots
    }
}

/// Immutable cleanup input captured before leaving the UI actor. Sidecar identities are resolved
/// once so the serialized filesystem operation cannot accidentally re-evaluate which source file
/// must be preserved after it starts.
nonisolated struct RAWArchiveSigningFailureCleanupRequest: Equatable, Sendable {
    let requestID: UUID
    let archiveURL: URL
    let archiveSidecarURL: URL
    let sourceSidecarURL: URL

    init(
        requestID: UUID = UUID(),
        archiveURL: URL,
        sourceURL: URL
    ) {
        let sidecars = XMPSidecarService()
        self.requestID = requestID
        self.archiveURL = archiveURL
        self.archiveSidecarURL = sidecars.sidecarURL(for: archiveURL)
        self.sourceSidecarURL = sidecars.sidecarURL(for: sourceURL)
    }
}

/// Durable per-item evidence from compensating cleanup. The two removals are deliberately
/// independent: a failure removing one artifact must not prevent removal of the other.
nonisolated enum RAWArchiveSigningFailureCleanupOutcome: Equatable, Sendable {
    case removed
    case alreadyAbsent
    case preservedSourceSidecar
    case removalFailed(String)
}

nonisolated struct RAWArchiveSigningFailureCleanupItemEvidence: Equatable, Sendable {
    let url: URL
    let outcome: RAWArchiveSigningFailureCleanupOutcome
}

/// Immutable evidence describing all durable state after a signing-failure cleanup attempt.
/// Cleanup is non-preemptible once submitted because leaving an unsigned archive behind is less
/// safe than honoring cancellation between the two compensating removals.
nonisolated struct RAWArchiveSigningFailureCleanupEvidence: Equatable, Sendable {
    let requestID: UUID
    let archive: RAWArchiveSigningFailureCleanupItemEvidence
    let archiveSidecar: RAWArchiveSigningFailureCleanupItemEvidence
    let sourceSidecarURL: URL
    let cancellationObservedBeforeCleanup: Bool
    let cancellationObservedAfterCleanup: Bool
}

nonisolated struct RAWArchiveSigningFailureCleanupIO: Sendable {
    let fileExists: @Sendable (URL) -> Bool
    let removeItem: @Sendable (URL) throws -> Void

    static let system = RAWArchiveSigningFailureCleanupIO(
        fileExists: { FileManager.default.fileExists(atPath: $0.path) },
        removeItem: { try FileManager.default.removeItem(at: $0) }
    )
}

/// Serializes signing-failure compensation away from MainActor. This actor intentionally has no
/// suspension point inside `cleanup`: once a request begins, both artifacts receive a removal
/// attempt and the caller gets truthful partial-cleanup evidence even if cancellation arrives.
actor RAWArchiveSigningFailureCleanupService {
    /// Keep synchronous volume access on a retained Dispatch worker while preserving the
    /// caller's task locals, cancellation, and serialized durable-operation boundaries.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    static let shared = RAWArchiveSigningFailureCleanupService()

    private let io: RAWArchiveSigningFailureCleanupIO

    init(
        io: RAWArchiveSigningFailureCleanupIO = .system,
        filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.raw-archive-signing-cleanup", qos: .utility
        )
    ) {
        self.filesystemQueue = filesystemQueue
        self.io = io
    }

    func cleanup(
        _ request: RAWArchiveSigningFailureCleanupRequest
    ) async -> RAWArchiveSigningFailureCleanupEvidence {
        let cancellationObservedBeforeCleanup = Task.isCancelled
        let archive = removeEvidence(for: request.archiveURL)

        let archiveSidecar: RAWArchiveSigningFailureCleanupItemEvidence
        if request.archiveSidecarURL.standardizedFileURL
            == request.sourceSidecarURL.standardizedFileURL {
            archiveSidecar = RAWArchiveSigningFailureCleanupItemEvidence(
                url: request.archiveSidecarURL,
                outcome: .preservedSourceSidecar
            )
        } else {
            archiveSidecar = removeEvidence(for: request.archiveSidecarURL)
        }

        return RAWArchiveSigningFailureCleanupEvidence(
            requestID: request.requestID,
            archive: archive,
            archiveSidecar: archiveSidecar,
            sourceSidecarURL: request.sourceSidecarURL,
            cancellationObservedBeforeCleanup: cancellationObservedBeforeCleanup,
            cancellationObservedAfterCleanup: Task.isCancelled
        )
    }

    private func removeEvidence(
        for url: URL
    ) -> RAWArchiveSigningFailureCleanupItemEvidence {
        guard io.fileExists(url) else {
            return RAWArchiveSigningFailureCleanupItemEvidence(
                url: url,
                outcome: .alreadyAbsent
            )
        }
        do {
            try io.removeItem(url)
            return RAWArchiveSigningFailureCleanupItemEvidence(
                url: url,
                outcome: .removed
            )
        } catch {
            return RAWArchiveSigningFailureCleanupItemEvidence(
                url: url,
                outcome: .removalFailed(error.localizedDescription)
            )
        }
    }
}

nonisolated enum RAWArchiveService {
    static var currentLocationMode: RAWArchiveLocationMode {
        let raw = AppDefaults.store.string(
            forKey: UserDefaultsKeys.rawArchiveLocationMode
        ) ?? RAWArchiveLocationMode.workFolderArchive.rawValue
        return RAWArchiveLocationMode(rawValue: raw) ?? .workFolderArchive
    }

    static var defaultIngestRootURL: URL {
        ImportConfiguration.defaultDestinationURL
    }

    static var ingestRootURL: URL {
        resolveBookmark(key: UserDefaultsKeys.rawArchiveSourceRootBookmark, removeOnFailure: false)
            ?? resolveBookmark(key: UserDefaultsKeys.importDestinationBookmark, removeOnFailure: false)
            ?? defaultIngestRootURL
    }

    static var archiveRootURL: URL? {
        resolveBookmark(key: UserDefaultsKeys.rawArchiveRootBookmark, removeOnFailure: false)
    }

    static var usesSourceRootOverride: Bool {
        AppDefaults.store.data(
            forKey: UserDefaultsKeys.rawArchiveSourceRootBookmark
        ) != nil
    }

    static func destinationFolder(
        for sourceURL: URL,
        manualDestination: URL? = nil,
        mode: RAWArchiveLocationMode = currentLocationMode,
        ingestRoot: URL? = nil,
        archiveRoot: URL? = nil
    ) throws -> URL {
        let sourceFolder = sourceURL.deletingLastPathComponent()

        switch mode {
        case .workFolderArchive:
            return sourceFolder.appendingPathComponent("Archive", isDirectory: true)

        case .mirroredArchiveRoot:
            let effectiveIngestRoot = (ingestRoot ?? ingestRootURL).standardizedFileURL
            guard let effectiveArchiveRoot = archiveRoot ?? archiveRootURL else {
                throw RAWArchiveLocationError.archiveRootNotConfigured
            }
            let relativeComponents = try relativePathComponents(
                from: effectiveIngestRoot,
                to: sourceFolder.standardizedFileURL,
                sourceURL: sourceURL
            )
            return relativeComponents.reduce(
                effectiveArchiveRoot.standardizedFileURL
            ) { partial, component in
                partial.appendingPathComponent(component, isDirectory: true)
            }

        case .askEveryTime:
            guard let manualDestination else {
                throw RAWArchiveLocationError.manualDestinationMissing
            }
            return manualDestination
        }
    }

    /// Chooses an image/XMP pair name without overwriting either file.
    static func uniqueDestinationURL(
        for sourceURL: URL,
        in outputFolder: URL,
        extension fileExtension: String
    ) -> URL {
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        var counter = 1

        while true {
            let suffix = counter == 1 ? "" : " \(counter)"
            let candidate = outputFolder
                .appendingPathComponent(baseName + suffix)
                .appendingPathExtension(fileExtension)
            let sidecar = XMPSidecarService().sidecarURL(for: candidate)
            if !FileManager.default.fileExists(atPath: candidate.path),
               !FileManager.default.fileExists(atPath: sidecar.path) {
                return candidate
            }
            counter += 1
        }
    }

    /// Copies the original XMP packet unchanged so develop settings remain external
    /// to the archived pixels. A same-basename archive beside its source already
    /// shares that sidecar and needs no copy.
    static func copySidecarIfPresent(
        from sourceURL: URL,
        to destinationURL: URL
    ) throws {
        let sidecars = XMPSidecarService()
        let sourceSidecar = sidecars.sidecarURL(for: sourceURL)
        let destinationSidecar = sidecars.sidecarURL(for: destinationURL)
        guard sourceSidecar.standardizedFileURL
                != destinationSidecar.standardizedFileURL,
              FileManager.default.fileExists(atPath: sourceSidecar.path)
        else {
            return
        }
        try FileManager.default.copyItem(
            at: sourceSidecar,
            to: destinationSidecar
        )
        // Throws: an archive without its orientation would display unrotated, so the caller's
        // transaction must fail rather than report success.
        try carryEmbeddedOrientation(from: sourceURL, intoArchiveSidecar: destinationSidecar,
                                     archiveURL: destinationURL)
    }

    /// Rendered (TIFF/JPEG XL) archives are written in the RAW's sensor frame whenever a
    /// sidecar exists (`EditedImageRenderer.ExportOrientationPolicy.rawArchive`), so the
    /// copied sidecar's crop/masks still line up and its `tiff:Orientation` orients the
    /// pixels exactly as it does the RAW. A sidecar without its own orientation relied on
    /// the RAW's embedded tag, which the rendered archive (EXIF 1) no longer carries; write
    /// that tag into the copy so the archive displays as the original does. DNG archives
    /// keep their own embedded orientation and are left byte-identical.
    private static func carryEmbeddedOrientation(
        from sourceURL: URL,
        intoArchiveSidecar sidecarURL: URL,
        archiveURL: URL
    ) throws {
        guard !SupportedImageFormats.isRaw(url: archiveURL),
              XMPSidecarService().sidecarOrientation(for: sourceURL) == nil else { return }
        let fileOrientation = FullScreenImageCache.fileEXIFOrientation(at: sourceURL)
        guard fileOrientation != 1 else { return }
        var xmp = try XMPSidecar.read(from: sidecarURL)
        let value = String(fileOrientation)
        xmp.setValue(.simple(value), namespace: XMPNamespace.tiff, property: "Orientation")
        xmp.setValue(.simple(value), namespace: XMPNamespace.exif, property: "Orientation")
        guard let data = XMPWriter.generateXML(xmp).data(using: .utf8) else { return }
        try data.write(to: sidecarURL, options: .atomic)
    }

    static func saveBookmark(for url: URL, key: String, removeOnFailure: Bool = true) {
        let didStartAccessing = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                url.stopAccessingSecurityScopedResource()
            }
        }
        do {
            let data = try url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            AppDefaults.store.set(data, forKey: key)
        } catch {
            if removeOnFailure { AppDefaults.store.removeObject(forKey: key) }
        }
    }

    /// `removeOnFailure: false` keeps a bookmark that can't resolve right now (for example an
    /// unmounted external volume) so the destination comes back when the drive does.
    static func resolveBookmark(key: String, removeOnFailure: Bool = true) -> URL? {
        guard let data = AppDefaults.store.data(forKey: key) else {
            return nil
        }
        var isStale = false
        do {
            let url = try URL(
                resolvingBookmarkData: data,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            if isStale {
                saveBookmark(for: url, key: key, removeOnFailure: removeOnFailure)
            }
            return url
        } catch {
            if removeOnFailure { AppDefaults.store.removeObject(forKey: key) }
            return nil
        }
    }

    private static func relativePathComponents(
        from root: URL,
        to child: URL,
        sourceURL: URL
    ) throws -> ArraySlice<String> {
        let rootComponents = root.pathComponents
        let childComponents = child.pathComponents
        guard childComponents.count >= rootComponents.count,
              Array(childComponents.prefix(rootComponents.count)) == rootComponents
        else {
            throw RAWArchiveLocationError.sourceOutsideIngestRoot(
                source: sourceURL,
                ingestRoot: root
            )
        }
        return childComponents.dropFirst(rootComponents.count)
    }
}
