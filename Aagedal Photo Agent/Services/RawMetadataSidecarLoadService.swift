import Foundation

nonisolated struct RawMetadataSidecarSnapshot: Equatable, Sendable {
    let requestID: UUID
    let imageURL: URL
    let folderURL: URL
    let text: String
    let byteCount: Int
}

nonisolated enum RawMetadataSidecarLoadResult: Equatable, Sendable {
    case loaded(RawMetadataSidecarSnapshot)
    case notFound(requestID: UUID, imageURL: URL, folderURL: URL)
    case cancelledBeforeRead(requestID: UUID)
    case cancelledAfterRead(requestID: UUID, imageURL: URL, byteCount: Int?)
}

nonisolated enum RawMetadataSidecarLoadError: LocalizedError, Equatable {
    case unsupportedEncoding

    var errorDescription: String? {
        String(localized: "Unable to encode app sidecar.")
    }
}

nonisolated struct RawMetadataSidecarAccess: Sendable {
    let readEncodedSidecar: @Sendable (URL, URL) throws -> Data?

    static let system = RawMetadataSidecarAccess { imageURL, folderURL in
        guard let sidecar = MetadataSidecarService().loadSidecar(
            for: imageURL,
            in: folderURL
        ) else {
            return nil
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(sidecar)
    }
}

/// Serializes app-sidecar reads and JSON encoding away from MainActor for the Raw Metadata
/// inspector. A synchronous filesystem read cannot be preempted after it starts, so cancellation
/// on either side of that read is represented explicitly and no partial text is published.
actor RawMetadataSidecarLoadService {
    static let shared = RawMetadataSidecarLoadService()

    // Keep blocking provider reads on a retained worker with the caller's task context.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    private let access: RawMetadataSidecarAccess

    init(access: RawMetadataSidecarAccess = .system,
         filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.raw-metadata.app-sidecar-read", qos: .utility
         )) {
        self.access = access
        self.filesystemQueue = filesystemQueue
    }

    func load(
        imageURL: URL,
        folderURL: URL,
        requestID: UUID
    ) throws -> RawMetadataSidecarLoadResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeRead(requestID: requestID)
        }

        let data = try access.readEncodedSidecar(imageURL, folderURL)
        guard !Task.isCancelled else {
            return .cancelledAfterRead(
                requestID: requestID,
                imageURL: imageURL,
                byteCount: data?.count
            )
        }
        guard let data else {
            return .notFound(
                requestID: requestID,
                imageURL: imageURL,
                folderURL: folderURL
            )
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw RawMetadataSidecarLoadError.unsupportedEncoding
        }

        return .loaded(RawMetadataSidecarSnapshot(
            requestID: requestID,
            imageURL: imageURL,
            folderURL: folderURL,
            text: text,
            byteCount: data.count
        ))
    }
}

nonisolated struct RawMetadataXMPSidecarSnapshot: Equatable, Sendable {
    let requestID: UUID
    let imageURL: URL
    let text: String
}

nonisolated enum RawMetadataXMPSidecarLoadResult: Equatable, Sendable {
    case loaded(RawMetadataXMPSidecarSnapshot)
    case notFound(requestID: UUID, imageURL: URL)
    case cancelledBeforeRead(requestID: UUID)
    case cancelledAfterRead(requestID: UUID, imageURL: URL)
}

nonisolated struct RawMetadataXMPSidecarAccess: Sendable {
    let readPrettyPrintedSidecar: @Sendable (URL) -> String?

    static let system = RawMetadataXMPSidecarAccess { imageURL in
        XMPSidecarService().prettyPrintedSidecarXML(for: imageURL)
    }
}

/// Serializes XMP sidecar existence, byte reads, and presentation formatting away from
/// MainActor for the Raw Metadata inspector. The synchronous read cannot be preempted after it
/// starts, so cancellation on each side of the access is explicit and cancelled text is never
/// published as current.
actor RawMetadataXMPSidecarLoadService {
    static let shared = RawMetadataXMPSidecarLoadService()

    // Keep blocking provider reads on a retained worker with the caller's task context.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    private let access: RawMetadataXMPSidecarAccess

    init(access: RawMetadataXMPSidecarAccess = .system,
         filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.raw-metadata.xmp-sidecar-read", qos: .utility
         )) {
        self.access = access
        self.filesystemQueue = filesystemQueue
    }

    func load(
        imageURL: URL,
        requestID: UUID
    ) -> RawMetadataXMPSidecarLoadResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeRead(requestID: requestID)
        }

        let text = access.readPrettyPrintedSidecar(imageURL)
        guard !Task.isCancelled else {
            return .cancelledAfterRead(requestID: requestID, imageURL: imageURL)
        }
        guard let text else {
            return .notFound(requestID: requestID, imageURL: imageURL)
        }
        return .loaded(RawMetadataXMPSidecarSnapshot(
            requestID: requestID,
            imageURL: imageURL,
            text: text
        ))
    }
}
