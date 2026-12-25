import CoreFoundation
import CoreImage
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Read-only Auto Draft solver for MCP clients. Runs `AutoDevelopDraftService` on retained
/// photo bytes under the normal cross-process photo reservation without mutating any photo
/// or sidecar. Applying Auto Draft requires an explicit native review request approved in
/// Photo Agent's Settings → Automation.
nonisolated enum MCPAutoDraftPreview {
    enum Failure: String, LocalizedError, Sendable {
        case invalidArguments = "invalid_arguments"
        case conflict = "metadata_conflict"
        case decodeFailed = "auto_draft_decode_failed"
        case solverFailed = "auto_draft_solver_failed"
        case outputLimit = "result_too_large"

        var errorDescription: String? {
            switch self {
            case .invalidArguments:
                "Auto Draft preview requires an absolute authorized photo path and optional boolean/mode flags (at least one stage enabled)."
            case .conflict:
                "Resolve the existing XMP conflict in Photo Agent before previewing Auto Draft."
            case .decodeFailed:
                "Photo Agent could not decode the retained source bytes for Auto Draft analysis."
            case .solverFailed:
                "Auto Draft could not compute adjustments for this photo."
            case .outputLimit:
                "The Auto Draft preview exceeded the output limit."
            }
        }
    }

    static let argumentKeys: Set<String> = [
        "path", "mode", "adjustWhiteBalance", "adjustTone", "adjustColor", "useFaceDetection",
    ]

    static var toolProperties: [String: MCPJSONValue] {
        [
            "path": .object(["type": .string("string"), "description": .string("Absolute canonical path to one photo under an authorized folder.")]),
            "mode": .object(["type": .string("string"), "enum": .array([.string("fast"), .string("advanced")]), "description": .string("fast (default) or advanced (adds Vision foreground segmentation & scene priors; VLM runs only in the app).")]),
            "adjustWhiteBalance": .object(["type": .string("boolean"), "description": .string("Solve white balance adjustments (default true).")]),
            "adjustTone": .object(["type": .string("boolean"), "description": .string("Solve exposure/contrast/highlights/shadows/whites/blacks (default true).")]),
            "adjustColor": .object(["type": .string("boolean"), "description": .string("Solve saturation adjustment (default true).")]),
            "useFaceDetection": .object(["type": .string("boolean"), "description": .string("Use Vision face-aware exposure and skin-tone balance (default true; disabled automatically if Anonymizer redaction is active).")]),
        ]
    }

    struct OptionsInput: Codable, Equatable, Sendable {
        let mode: String
        let adjustWhiteBalance: Bool
        let adjustTone: Bool
        let adjustColor: Bool
        let useFaceDetection: Bool

        init(arguments: [String: MCPJSONValue]) throws {
            let modeStr: String
            if let raw = arguments["mode"] {
                guard let s = raw.stringValue, ["fast", "advanced"].contains(s) else {
                    throw Failure.invalidArguments
                }
                modeStr = s
            } else {
                modeStr = "fast"
            }
            func flag(_ key: String, defaultValue: Bool) throws -> Bool {
                guard let raw = arguments[key] else { return defaultValue }
                guard case .bool(let v) = raw else { throw Failure.invalidArguments }
                return v
            }
            let wb = try flag("adjustWhiteBalance", defaultValue: true)
            let tone = try flag("adjustTone", defaultValue: true)
            let color = try flag("adjustColor", defaultValue: true)
            let faces = try flag("useFaceDetection", defaultValue: true)
            guard wb || tone || color else { throw Failure.invalidArguments }
            self.mode = modeStr
            self.adjustWhiteBalance = wb
            self.adjustTone = tone
            self.adjustColor = color
            self.useFaceDetection = faces
        }

        var draftOptions: AutoDevelopDraftOptions {
            AutoDevelopDraftOptions(
                adjustWhiteBalance: adjustWhiteBalance,
                adjustTone: adjustTone,
                adjustColor: adjustColor,
                useFaceDetection: useFaceDetection,
                mode: AutoDevelopDraftMode(rawValue: mode) ?? .fast
            )
        }

        var protocolValue: MCPJSONValue {
            .object([
                "mode": .string(mode),
                "adjustWhiteBalance": .bool(adjustWhiteBalance),
                "adjustTone": .bool(adjustTone),
                "adjustColor": .bool(adjustColor),
                "useFaceDetection": .bool(useFaceDetection),
            ])
        }
    }

    static func preview(arguments: [String: MCPJSONValue], facade: MCPAutomationFacade) throws -> MCPJSONValue {
        guard Set(arguments.keys).isSubset(of: argumentKeys),
              let path = arguments["path"]?.stringValue, path.hasPrefix("/"),
              !path.contains("\0"), path.utf8.count <= 4096 else {
            throw Failure.invalidArguments
        }
        let optionsInput = try OptionsInput(arguments: arguments)
        let options = optionsInput.draftOptions

        return try facade.withPhotoSnapshot(path: path) { snapshot in
            try Task.checkCancellation()
            let read = try MCPMetadataSnapshotReader.read(snapshot)
            guard !read.resolution.hasXMPConflict else { throw Failure.conflict }
            let existing = read.resolution.metadata.cameraRaw
            let (image, sourceContext) = try decodeRetainedSource(
                data: snapshot.sourceBytes,
                url: snapshot.target.url
            )
            try Task.checkCancellation()
            guard let draft = AutoDevelopDraftService().generateDraft(
                for: image,
                context: sourceContext,
                existingSettings: existing,
                options: options
            ) else {
                throw Failure.solverFailed
            }
            let merged = draft.applying(
                to: existing,
                options: options,
                usesIncrementalWhiteBalance: sourceContext.usesIncrementalWhiteBalance
            )
            let result = MCPJSONValue.object([
                "schemaVersion": .integer(1),
                "canonicalPath": .string(snapshot.target.url.path),
                "rootID": .string(snapshot.target.rootID.uuidString.lowercased()),
                "sourceRevision": .string(snapshot.sourceRevision),
                "xmpSidecarRevision": .string(snapshot.xmpSidecarRevision),
                "appSidecarRevision": .string(snapshot.appSidecarRevision),
                "options": optionsInput.protocolValue,
                "usesIncrementalWhiteBalance": .bool(sourceContext.usesIncrementalWhiteBalance),
                "before": try existing.map(settingsJSON) ?? .null,
                "proposedDelta": try settingsJSON(draft.settings),
                "after": try settingsJSON(merged),
                "diagnostics": diagnosticsJSON(draft.diagnostics),
                "hasPendingChanges": .bool(read.resolution.hasPendingChanges),
                "previewOnly": .bool(true),
                "mutationAuthorized": .bool(false),
                "vlmGuidanceAvailableInHelper": .bool(false),
                "warnings": .array([
                    .string("Read-only Auto Draft preview solved from retained source bytes. No XMP sidecar or photo file was modified. To apply Auto Draft, submit a review request via request_auto_draft_review and approve it in Photo Agent."),
                ]),
            ])
            guard try JSONEncoder().encode(result).count <= MCPServerConstants.maximumToolResultBytes else {
                throw Failure.outputLimit
            }
            return result
        }
    }

    private static func decodeRetainedSource(data: Data, url: URL) throws -> (CIImage, AutoDevelopSourceContext) {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width.isFinite, height.isFinite, width > 0, height > 0 else {
            throw Failure.decodeFailed
        }
        let rawOrientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let orientation = (1...8).contains(rawOrientation) ? rawOrientation : 1

        if MCPPhotoFormatCatalog.rawExtensions.contains(url.pathExtension.lowercased()) {
            let domain = MCPServerConstants.preferencesSuiteName as CFString
            _ = CFPreferencesAppSynchronize(domain)
            let profileRaw = CFPreferencesCopyAppValue(UserDefaultsKeys.rawDecodeProfile as CFString, domain) as? String ?? ""
            let decoderRaw = CFPreferencesCopyAppValue(UserDefaultsKeys.rawDecoderVersionPreference as CFString, domain) as? String ?? ""
            let hint = CGImageSourceGetType(source).map { $0 as String }
            guard let hint, let detectedType = UTType(hint), detectedType.conforms(to: .rawImage),
                  let filter = CIRAWFilter(imageData: data, identifierHint: hint),
                  let decoded = RAWSourceDecoder.decode(
                    filter,
                    draftMode: false,
                    maxPixelSize: 1280,
                    nativeLongestSide: CGFloat(max(width, height)),
                    profile: RAWDecodeProfile(storedRawValue: profileRaw) ?? .camera,
                    decoderPreference: RAWDecoderVersionPreference(rawValue: decoderRaw) ?? .auto
                  ),
                  !decoded.image.extent.isInfinite, !decoded.image.extent.isEmpty else {
                throw Failure.decodeFailed
            }
            let context = AutoDevelopSourceContext(
                usesIncrementalWhiteBalance: false,
                asShotNeutralTemperature: Double(decoded.neutralTemperature),
                asShotNeutralTint: Double(decoded.neutralTint),
                sourceHasHDRHeadroom: true,
                exifOrientation: orientation
            )
            return (decoded.image, context)
        } else {
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1280,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
                throw Failure.decodeFailed
            }
            let context = AutoDevelopSourceContext(
                usesIncrementalWhiteBalance: true,
                asShotNeutralTemperature: 6_500,
                asShotNeutralTint: 0,
                sourceHasHDRHeadroom: false,
                exifOrientation: orientation
            )
            return (CIImage(cgImage: cgImage), context)
        }
    }

    private static func settingsJSON(_ settings: CameraRawSettings) throws -> MCPJSONValue {
        try JSONDecoder().decode(MCPJSONValue.self, from: JSONEncoder().encode(settings))
    }

    private static func diagnosticsJSON(_ d: AutoDevelopDiagnostics) -> MCPJSONValue {
        func optFloat(_ value: Float?) -> MCPJSONValue {
            guard let value, value.isFinite else { return .null }
            return .number(Double(value))
        }
        func optDouble(_ value: Double?) -> MCPJSONValue {
            guard let value, value.isFinite else { return .null }
            return .number(value)
        }
        return .object([
            "mode": .string(d.mode.rawValue),
            "detectedFaceCount": .integer(Int64(d.detectedFaceCount)),
            "primaryFaceCount": .integer(Int64(d.primaryFaceCount)),
            "usedFaceExposure": .bool(d.usedFaceExposure),
            "usedForegroundMask": .bool(d.usedForegroundMask),
            "usedSaliencyFallback": .bool(d.usedSaliencyFallback),
            "usedSceneClassification": .bool(d.usedSceneClassification),
            "usedVLMGuidance": .bool(d.usedVLMGuidance),
            "faceLumaBefore": optFloat(d.faceLumaBefore),
            "faceLumaAfter": optFloat(d.faceLumaAfter),
            "facePeakAfter": optFloat(d.facePeakAfter),
            "targetFaceLuma": optFloat(d.targetFaceLuma),
            "blackPointBefore": .number(Double(d.blackPointBefore.isFinite ? d.blackPointBefore : 0)),
            "blackPointAfter": .number(Double(d.blackPointAfter.isFinite ? d.blackPointAfter : 0)),
            "whitePointBefore": .number(Double(d.whitePointBefore.isFinite ? d.whitePointBefore : 0)),
            "whitePointAfter": .number(Double(d.whitePointAfter.isFinite ? d.whitePointAfter : 0)),
            "medianChromaBefore": .number(Double(d.medianChromaBefore.isFinite ? d.medianChromaBefore : 0)),
            "medianChromaAfter": .number(Double(d.medianChromaAfter.isFinite ? d.medianChromaAfter : 0)),
            "solvedTemperatureKelvin": optDouble(d.solvedTemperatureKelvin),
            "solvedTint": optDouble(d.solvedTint),
            "needsReview": .bool(d.needsReview),
            "reviewReasons": .array(d.reviewReasons.map(MCPJSONValue.string)),
            "summaryNotice": .string(d.summaryNotice),
        ])
    }
}

/// Durable coordination store for helper-submitted Auto Draft review intents.
/// Approval and execution occur exclusively inside the running Photo Agent app.
nonisolated final class MCPAutoDraftReviewRequestStore: Sendable {
    enum Failure: String, Error, Equatable, LocalizedError {
        case invalidArguments = "invalid_arguments"
        case unknownRequest = "unknown_auto_draft_review_request"
        case conflictingRequest = "conflicting_auto_draft_review_request"
        case staleEpoch = "stale_auto_draft_review_request_epoch"
        case expiredRequest = "expired_auto_draft_review_request"
        case invalidTransition = "invalid_auto_draft_review_request_transition"
        case capacity = "auto_draft_review_request_capacity"
        case invalidStorage = "invalid_auto_draft_review_request_storage"
        case storageUnavailable = "auto_draft_review_request_storage_unavailable"

        var errorDescription: String? {
            switch self {
            case .invalidArguments: "Provide canonical lowercase requestID/requestEpoch, 1–64 authorized photo paths, and valid Auto Draft options."
            case .unknownRequest: "The Auto Draft review request is not retained."
            case .conflictingRequest: "This request identifier already names a different Auto Draft request."
            case .staleEpoch: "Refresh Auto Draft review capacity and use its current requestEpoch."
            case .expiredRequest: "This Auto Draft review request expired. Submit a fresh request."
            case .invalidTransition: "This Auto Draft review request cannot enter the requested state."
            case .capacity: "The bounded Auto Draft review request archive is full."
            case .invalidStorage: "The Auto Draft review request archive could not be verified."
            case .storageUnavailable: "Private Auto Draft review request storage is unavailable."
            }
        }
    }

    enum State: String, Codable, Sendable { case awaitingReview, cancelled, admitted, linked }

    struct Intent: Codable, Equatable, Sendable {
        let canonicalPaths: [String]
        let rootIDs: [String]
        let options: MCPAutoDraftPreview.OptionsInput
        let preparedAt: Date
        let expiresAt: Date
    }

    struct Record: Codable, Equatable, Sendable {
        let requestID: String
        let requestEpoch: String
        let intent: Intent
        let intentSHA256: String
        let createdAt: Date
        fileprivate(set) var updatedAt: Date
        fileprivate(set) var state: State
        fileprivate(set) var cancellationRequestedAt: Date?
        fileprivate(set) var operationID: String?
        fileprivate(set) var admittedAt: Date?
        fileprivate(set) var linkedAt: Date?

        var protocolValue: MCPJSONValue {
            var obj: [String: MCPJSONValue] = [
                "schemaVersion": .integer(1),
                "requestID": .string(requestID),
                "requestEpoch": .string(requestEpoch),
                "status": .string(state.rawValue),
                "photoCount": .integer(Int64(intent.canonicalPaths.count)),
                "paths": .array(intent.canonicalPaths.map(MCPJSONValue.string)),
                "options": intent.options.protocolValue,
                "intentSHA256": .string(intentSHA256),
                "preparedAt": .string(intent.preparedAt.ISO8601Format()),
                "expiresAt": .string(intent.expiresAt.ISO8601Format()),
                "createdAt": .string(createdAt.ISO8601Format()),
                "updatedAt": .string(updatedAt.ISO8601Format()),
                "operationID": operationID.map(MCPJSONValue.string) ?? .null,
                "cancellationRequested": .bool(cancellationRequestedAt != nil),
                "consentGranted": .bool(false),
                "executionAvailable": .bool(false),
            ]
            if let cancellationRequestedAt {
                obj["cancellationRequestedAt"] = .string(cancellationRequestedAt.ISO8601Format())
            }
            return .object(obj)
        }
    }

    struct CapacitySnapshot: Equatable, Sendable {
        let epoch: UUID
        let retainedCount: Int
        let maximumRecords: Int
        let cancelledBeforeAdmissionCount: Int
    }

    private struct Archive: Codable { var schemaVersion: Int; var currentEpoch: String; var records: [Record] }
    private struct Envelope: Codable { let payload: Data; let sha256: String }

    static let lifetime: TimeInterval = 900
    static let maximumPhotos = 64

    let storageDirectory: URL
    private let persistence: AutomationOperationPersistence
    private let maximumRecords: Int
    private let maximumBytes: Int
    private let clock: @Sendable () -> Date

    init(
        storageDirectory: URL,
        maximumRecords: Int = 64,
        maximumBytes: Int = 1_048_576,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.storageDirectory = storageDirectory
        self.maximumRecords = min(max(0, maximumRecords), 64)
        self.maximumBytes = min(max(0, maximumBytes), 1_048_576)
        self.clock = clock
        self.persistence = AutomationOperationPersistence(directory: storageDirectory, maximumBytes: self.maximumBytes)
    }

    static func defaultStorageDirectory() throws -> URL {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw Failure.storageUnavailable
        }
        return base.appendingPathComponent("Aagedal Photo Agent/Automation/.aagedal-photo-agent-auto-draft-review-requests", isDirectory: true)
    }

    static var requestProperties: [String: MCPJSONValue] {
        [
            "requestID": .object(["type": .string("string"), "format": .string("uuid")]),
            "requestEpoch": .object(["type": .string("string"), "format": .string("uuid")]),
            "paths": .object([
                "type": .string("array"),
                "minItems": .integer(1),
                "maxItems": .integer(Int64(maximumPhotos)),
                "items": .object(["type": .string("string")]),
                "description": .string("1–64 absolute canonical paths to explicitly authorized photos."),
            ]),
            "mode": .object(["type": .string("string"), "enum": .array([.string("fast"), .string("advanced")])]),
            "adjustWhiteBalance": .object(["type": .string("boolean")]),
            "adjustTone": .object(["type": .string("boolean")]),
            "adjustColor": .object(["type": .string("boolean")]),
            "useFaceDetection": .object(["type": .string("boolean")]),
        ]
    }

    func capacitySnapshot() throws -> CapacitySnapshot {
        try transaction { archive in
            CapacitySnapshot(
                epoch: UUID(uuidString: archive.currentEpoch)!,
                retainedCount: archive.records.count,
                maximumRecords: maximumRecords,
                cancelledBeforeAdmissionCount: archive.records.filter { $0.state == .cancelled }.count
            )
        }
    }

    func records() throws -> [Record] {
        try transaction(readOnly: true) { $0.records }
    }

    func inspect(_ requestID: UUID, requestEpoch: UUID) throws -> Record {
        try transaction(readOnly: true) { archive in
            guard let record = archive.records.first(where: { $0.requestID == requestID.uuidString.lowercased() }) else {
                throw Failure.unknownRequest
            }
            guard record.requestEpoch == requestEpoch.uuidString.lowercased() else {
                throw Failure.staleEpoch
            }
            return record
        }
    }

    func request(
        requestID: UUID,
        requestEpoch: UUID,
        arguments: [String: MCPJSONValue],
        authorizationStore: MCPAuthorizationStore
    ) throws -> Record {
        guard case .array(let rawPaths) = arguments["paths"],
              !rawPaths.isEmpty, rawPaths.count <= Self.maximumPhotos else {
            throw Failure.invalidArguments
        }
        let optionArgs = arguments.filter { !["requestID", "requestEpoch", "paths"].contains($0.key) }
        let options: MCPAutoDraftPreview.OptionsInput
        do { options = try MCPAutoDraftPreview.OptionsInput(arguments: optionArgs) }
        catch { throw Failure.invalidArguments }

        var canonicalPaths: [String] = []
        var rootIDs: [String] = []
        var seenPaths = Set<String>()
        for item in rawPaths {
            guard let rawPath = item.stringValue else { throw Failure.invalidArguments }
            let target = try authorizationStore.authorizeExistingPath(rawPath)
            guard !target.isDirectory,
                  MCPPhotoFormatCatalog.fileExtensions.contains(target.url.pathExtension.lowercased()) else {
                throw Failure.invalidArguments
            }
            let key = target.url.path.lowercased()
            guard seenPaths.insert(key).inserted else { throw Failure.invalidArguments }
            canonicalPaths.append(target.url.path)
            rootIDs.append(target.rootID.uuidString.lowercased())
        }

        // Exact retry returns original evidence even after expiry/cancellation.
        do {
            let existing = try inspect(requestID, requestEpoch: requestEpoch)
            guard existing.intent.canonicalPaths == canonicalPaths,
                  existing.intent.options == options else {
                throw Failure.conflictingRequest
            }
            return existing
        } catch Failure.unknownRequest {}

        let now = clock()
        let intent = Intent(
            canonicalPaths: canonicalPaths,
            rootIDs: rootIDs,
            options: options,
            preparedAt: now,
            expiresAt: now.addingTimeInterval(Self.lifetime)
        )
        let digest = try Self.intentDigest(intent)
        return try transaction { archive in
            let id = requestID.uuidString.lowercased()
            let epoch = requestEpoch.uuidString.lowercased()
            if let existing = archive.records.first(where: { $0.requestID == id }) {
                guard existing.requestEpoch == epoch else { throw Failure.staleEpoch }
                guard existing.intent.canonicalPaths == canonicalPaths,
                      existing.intent.options == options else { throw Failure.conflictingRequest }
                return existing
            }
            guard archive.currentEpoch == epoch else { throw Failure.staleEpoch }
            guard archive.records.count < maximumRecords else { throw Failure.capacity }
            let record = Record(
                requestID: id,
                requestEpoch: epoch,
                intent: intent,
                intentSHA256: digest,
                createdAt: now,
                updatedAt: now,
                state: .awaitingReview
            )
            archive.records.append(record)
            return record
        }
    }

    func cancel(_ requestID: UUID, requestEpoch: UUID) throws -> Record {
        try transaction { archive in
            guard let index = archive.records.firstIndex(where: { $0.requestID == requestID.uuidString.lowercased() }) else {
                throw Failure.unknownRequest
            }
            guard archive.records[index].requestEpoch == requestEpoch.uuidString.lowercased() else {
                throw Failure.staleEpoch
            }
            if archive.records[index].cancellationRequestedAt != nil { return archive.records[index] }
            let now = clock()
            if archive.records[index].state == .awaitingReview {
                archive.records[index].state = .cancelled
            }
            archive.records[index].cancellationRequestedAt = now
            archive.records[index].updatedAt = now
            return archive.records[index]
        }
    }

    func admitAndLink(
        _ requestID: UUID,
        requestEpoch: UUID,
        operationID: UUID
    ) throws -> Record {
        try transaction { archive in
            guard let index = archive.records.firstIndex(where: { $0.requestID == requestID.uuidString.lowercased() }) else {
                throw Failure.unknownRequest
            }
            let record = archive.records[index]
            guard record.requestEpoch == requestEpoch.uuidString.lowercased() else { throw Failure.staleEpoch }
            guard record.state == .awaitingReview, record.cancellationRequestedAt == nil else {
                throw Failure.invalidTransition
            }
            let now = clock()
            guard now < record.intent.expiresAt else { throw Failure.expiredRequest }
            archive.records[index].state = .linked
            archive.records[index].operationID = operationID.uuidString.lowercased()
            archive.records[index].admittedAt = now
            archive.records[index].linkedAt = now
            archive.records[index].updatedAt = now
            return archive.records[index]
        }
    }

    @discardableResult
    func recoverCancelledCapacity(expectedEpoch: UUID) throws -> UUID {
        try transaction { archive in
            guard archive.currentEpoch == expectedEpoch.uuidString.lowercased() else { throw Failure.staleEpoch }
            guard archive.records.contains(where: { $0.state == .cancelled }) else { throw Failure.invalidTransition }
            archive.records.removeAll { $0.state == .cancelled }
            let next = UUID()
            archive.currentEpoch = next.uuidString.lowercased()
            return next
        }
    }

    func checkFresh(_ record: Record) throws {
        guard record.state == .awaitingReview, record.cancellationRequestedAt == nil else {
            throw Failure.invalidTransition
        }
        guard clock() < record.intent.expiresAt else { throw Failure.expiredRequest }
    }

    private func transaction<T>(readOnly: Bool = false, _ body: (inout Archive) throws -> T) throws -> T {
        do {
            return try persistence.transaction(readOnly: readOnly) { data in
                var archive = try data.map(decode) ?? Archive(schemaVersion: 1, currentEpoch: UUID().uuidString.lowercased(), records: [])
                let result = try body(&archive)
                if readOnly { return (result, data ?? Data()) }
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                let payload = try encoder.encode(archive)
                let bytes = try encoder.encode(Envelope(payload: payload, sha256: Self.digest(payload)))
                guard bytes.count <= maximumBytes else { throw Failure.capacity }
                return (result, bytes)
            }
        } catch let error as AutomationOperationRegistry.Failure {
            switch error {
            case .capacity: throw Failure.capacity
            case .invalidStorage: throw Failure.invalidStorage
            default: throw Failure.storageUnavailable
            }
        }
    }

    private func decode(_ bytes: Data) throws -> Archive {
        do {
            let envelope = try JSONDecoder().decode(Envelope.self, from: bytes)
            guard Self.digest(envelope.payload) == envelope.sha256 else { throw Failure.invalidStorage }
            let archive = try JSONDecoder().decode(Archive.self, from: envelope.payload)
            guard archive.schemaVersion == 1,
                  UUID(uuidString: archive.currentEpoch)?.uuidString.lowercased() == archive.currentEpoch,
                  archive.records.count <= maximumRecords else { throw Failure.invalidStorage }
            return archive
        } catch { throw Failure.invalidStorage }
    }

    private static func intentDigest(_ intent: Intent) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return digest(try encoder.encode(intent))
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
