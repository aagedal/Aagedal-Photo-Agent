import CoreFoundation
import CryptoKit
import Foundation
import ImageIO

/// Read-only export settings inspection and local rendered-image export planning for MCP clients.
/// Covers Standard/Advanced Image Export only (no rendering or file writes occur in the helper).
/// Executing an export requires an explicit review request approved in Photo Agent's Settings → Automation.
nonisolated enum MCPExportPlanning {
    enum Failure: String, LocalizedError, Sendable {
        case invalidArguments = "invalid_arguments"
        case destinationRequired = "export_destination_required"
        case conflict = "metadata_conflict"
        case outputLimit = "result_too_large"

        var errorDescription: String? {
            switch self {
            case .invalidArguments:
                "Provide 1–64 authorized photo paths and valid SDR/HDR export format, gamut, quality (0.1...1.0), resolution, and location options."
            case .destinationRequired:
                "destinationPath (an explicitly authorized directory) is required when locationMode is specificFolder."
            case .conflict:
                "Resolve existing XMP conflicts in Photo Agent before planning an export."
            case .outputLimit:
                "The export plan exceeded the output limit."
            }
        }
    }

    static let maximumPhotos = 64

    struct EffectiveSettings: Codable, Equatable, Sendable {
        let sdrFormat: String
        let sdrQuality: Double
        let sdrGamut: String
        let hdrFormat: String
        let hdrQuality: Double
        let hdrGamut: String
        let tiffCompression: String
        let resolutionLimit: String
        let locationMode: String
        let customSubfolderName: String
        let destinationPath: String?
        let collisionPolicy: String

        static func fromPreferences() -> EffectiveSettings {
            let domain = MCPServerConstants.preferencesSuiteName as CFString
            _ = CFPreferencesAppSynchronize(domain)
            func str(_ key: String) -> String? {
                CFPreferencesCopyAppValue(key as CFString, domain) as? String
            }
            func dbl(_ key: String, fallback: Double) -> Double {
                guard let n = CFPreferencesCopyAppValue(key as CFString, domain) as? NSNumber,
                      CFGetTypeID(n) != CFBooleanGetTypeID() else { return fallback }
                let v = n.doubleValue
                return (v.isFinite && v >= 0.1 && v <= 1.0) ? v : fallback
            }
            let sdrFormat = ExportFormatSDR(rawValue: str(UserDefaultsKeys.exportFormatSDR) ?? "") ?? .jpeg
            let hdrFormat = ExportFormatHDR(rawValue: str(UserDefaultsKeys.exportFormatHDR) ?? "") ?? .jpegGainMap
            let sdrGamut = TargetColorGamut(rawValue: str(UserDefaultsKeys.exportColorGamutSDR) ?? "") ?? .sRGB
            let hdrGamut = TargetColorGamut(rawValue: str(UserDefaultsKeys.exportColorGamutHDR) ?? "") ?? .displayP3
            let tiff = TIFFCompression(rawValue: str(UserDefaultsKeys.exportTIFFCompression) ?? "") ?? .lzw
            let res = ExportResolutionLimit(rawValue: str(UserDefaultsKeys.exportResolutionLimit) ?? "") ?? .original
            let rawMode = ExportLocationMode(rawValue: str(UserDefaultsKeys.exportLocationMode) ?? "") ?? .formatSubfolder
            // `askOnSave` cannot prompt from a headless helper; default plans to `formatSubfolder` unless overridden.
            let mode = rawMode == .askOnSave ? .formatSubfolder : rawMode
            let customName = (str(UserDefaultsKeys.exportCustomSubfolderName) ?? "Edited")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            return EffectiveSettings(
                sdrFormat: sdrFormat.rawValue,
                sdrQuality: dbl(UserDefaultsKeys.exportQualitySDR, fallback: 0.9),
                sdrGamut: sdrGamut.rawValue,
                hdrFormat: hdrFormat.rawValue,
                hdrQuality: dbl(UserDefaultsKeys.exportQualityHDR, fallback: 0.9),
                hdrGamut: hdrGamut.rawValue,
                tiffCompression: tiff.rawValue,
                resolutionLimit: res.rawValue,
                locationMode: mode.rawValue,
                customSubfolderName: customName.isEmpty ? "Edited" : customName,
                destinationPath: nil,
                collisionPolicy: "appendNumber"
            )
        }

        static func resolved(
            arguments: [String: MCPJSONValue],
            authorizationStore: MCPAuthorizationStore
        ) throws -> EffectiveSettings {
            let defaults = fromPreferences()
            func parseEnum<T: RawRepresentable>(_ key: String, type: T.Type, fallback: String) throws -> String where T.RawValue == String {
                guard let raw = arguments[key] else { return fallback }
                guard let s = raw.stringValue, T(rawValue: s) != nil else { throw Failure.invalidArguments }
                return s
            }
            func parseQuality(_ key: String, fallback: Double) throws -> Double {
                guard let raw = arguments[key] else { return fallback }
                let value: Double
                switch raw {
                case .integer(let i): value = Double(i)
                case .number(let d): value = d
                default: throw Failure.invalidArguments
                }
                guard value.isFinite, (0.1...1.0).contains(value) else { throw Failure.invalidArguments }
                return value
            }

            let sdrFormat = try parseEnum("sdrFormat", type: ExportFormatSDR.self, fallback: defaults.sdrFormat)
            let hdrFormat = try parseEnum("hdrFormat", type: ExportFormatHDR.self, fallback: defaults.hdrFormat)
            let sdrGamut = try parseEnum("sdrGamut", type: TargetColorGamut.self, fallback: defaults.sdrGamut)
            let hdrGamut = try parseEnum("hdrGamut", type: TargetColorGamut.self, fallback: defaults.hdrGamut)
            let tiffCompression = try parseEnum("tiffCompression", type: TIFFCompression.self, fallback: defaults.tiffCompression)
            let resolutionLimit = try parseEnum("resolutionLimit", type: ExportResolutionLimit.self, fallback: defaults.resolutionLimit)
            let sdrQuality = try parseQuality("sdrQuality", fallback: defaults.sdrQuality)
            let hdrQuality = try parseQuality("hdrQuality", fallback: defaults.hdrQuality)

            let locationMode: String
            if let rawMode = arguments["locationMode"] {
                guard let s = rawMode.stringValue,
                      ["sameAsOriginal", "formatSubfolder", "customSubfolder", "specificFolder"].contains(s) else {
                    throw Failure.invalidArguments
                }
                locationMode = s
            } else if arguments["destinationPath"] != nil {
                locationMode = "specificFolder"
            } else {
                locationMode = defaults.locationMode == "specificFolder" ? "formatSubfolder" : defaults.locationMode
            }

            func sanitizedSubfolderName(_ raw: String) -> String? {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed.count <= 128,
                      trimmed != ".", trimmed != "..",
                      !trimmed.contains("/"), !trimmed.contains("\\"), !trimmed.contains("\0"),
                      !trimmed.hasPrefix(".") else {
                    return nil
                }
                return trimmed
            }
            let customSubfolderName: String
            if let rawCustom = arguments["customSubfolderName"] {
                guard let s = rawCustom.stringValue,
                      let valid = sanitizedSubfolderName(s) else {
                    throw Failure.invalidArguments
                }
                customSubfolderName = valid
            } else {
                customSubfolderName = sanitizedSubfolderName(defaults.customSubfolderName) ?? "Edited"
            }

            let destinationPath: String?
            if let rawDest = arguments["destinationPath"] {
                guard let s = rawDest.stringValue else { throw Failure.invalidArguments }
                let target = try authorizationStore.authorizeExistingPath(s)
                guard target.isDirectory else { throw Failure.invalidArguments }
                destinationPath = target.url.path
            } else {
                destinationPath = nil
            }
            if locationMode == "specificFolder" && destinationPath == nil {
                throw Failure.destinationRequired
            }

            let collisionPolicy: String
            if let rawPolicy = arguments["collisionPolicy"] {
                guard let s = rawPolicy.stringValue, ["appendNumber", "replaceExisting"].contains(s) else {
                    throw Failure.invalidArguments
                }
                collisionPolicy = s
            } else {
                collisionPolicy = "appendNumber"
            }

            return EffectiveSettings(
                sdrFormat: sdrFormat,
                sdrQuality: sdrQuality,
                sdrGamut: sdrGamut,
                hdrFormat: hdrFormat,
                hdrQuality: hdrQuality,
                hdrGamut: hdrGamut,
                tiffCompression: tiffCompression,
                resolutionLimit: resolutionLimit,
                locationMode: locationMode,
                customSubfolderName: customSubfolderName,
                destinationPath: destinationPath,
                collisionPolicy: collisionPolicy
            )
        }

        var protocolValue: MCPJSONValue {
            .object([
                "sdrFormat": .string(sdrFormat),
                "sdrQuality": .number(sdrQuality),
                "sdrGamut": .string(sdrGamut),
                "hdrFormat": .string(hdrFormat),
                "hdrQuality": .number(hdrQuality),
                "hdrGamut": .string(hdrGamut),
                "tiffCompression": .string(tiffCompression),
                "resolutionLimit": .string(resolutionLimit),
                "locationMode": .string(locationMode),
                "customSubfolderName": .string(customSubfolderName),
                "destinationPath": destinationPath.map(MCPJSONValue.string) ?? .null,
                "collisionPolicy": .string(collisionPolicy),
            ])
        }
    }

    static var planProperties: [String: MCPJSONValue] {
        [
            "paths": .object([
                "type": .string("array"),
                "minItems": .integer(1),
                "maxItems": .integer(Int64(maximumPhotos)),
                "items": .object(["type": .string("string")]),
                "description": .string("1–64 absolute canonical paths to explicitly authorized photos."),
            ]),
            "destinationPath": .object(["type": .string("string"), "description": .string("Optional authorized destination directory (required when locationMode is specificFolder).")]),
            "sdrFormat": .object(["type": .string("string"), "enum": .array(ExportFormatSDR.allCases.map { .string($0.rawValue) })]),
            "sdrQuality": .object(["type": .string("number"), "minimum": .number(0.1), "maximum": .number(1.0)]),
            "sdrGamut": .object(["type": .string("string"), "enum": .array(TargetColorGamut.allCases.map { .string($0.rawValue) })]),
            "hdrFormat": .object(["type": .string("string"), "enum": .array(ExportFormatHDR.allCases.map { .string($0.rawValue) })]),
            "hdrQuality": .object(["type": .string("number"), "minimum": .number(0.1), "maximum": .number(1.0)]),
            "hdrGamut": .object(["type": .string("string"), "enum": .array(TargetColorGamut.allCases.map { .string($0.rawValue) })]),
            "tiffCompression": .object(["type": .string("string"), "enum": .array(TIFFCompression.allCases.map { .string($0.rawValue) })]),
            "resolutionLimit": .object(["type": .string("string"), "enum": .array(ExportResolutionLimit.allCases.map { .string($0.rawValue) })]),
            "locationMode": .object(["type": .string("string"), "enum": .array([.string("formatSubfolder"), .string("customSubfolder"), .string("sameAsOriginal"), .string("specificFolder")])]),
            "customSubfolderName": .object(["type": .string("string"), "maxLength": .integer(128)]),
            "collisionPolicy": .object(["type": .string("string"), "enum": .array([.string("appendNumber"), .string("replaceExisting")])]),
        ]
    }

    // MARK: - get_export_settings

    static func settingsCatalog(authorizationStore: MCPAuthorizationStore) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled else { throw MCPAuthorizationError.disabled }
        let current = EffectiveSettings.fromPreferences()
        return [
            "schemaVersion": .integer(1),
            "currentDefaults": current.protocolValue,
            "supportedSDRFormats": .array(ExportFormatSDR.allCases.map { fmt in
                .object([
                    "id": .string(fmt.rawValue),
                    "displayName": .string(fmt.displayName),
                    "fileExtension": .string(fmt.fileExtension),
                    "supportsQuality": .bool(fmt.supportsQuality),
                    "description": .string(fmt.description),
                ])
            }),
            "supportedHDRFormats": .array(ExportFormatHDR.allCases.map { fmt in
                .object([
                    "id": .string(fmt.rawValue),
                    "displayName": .string(fmt.displayName),
                    "fileExtension": .string(fmt.fileExtension),
                    "supportsQuality": .bool(fmt.supportsQuality),
                    "description": .string(fmt.description),
                ])
            }),
            "supportedGamuts": .array(TargetColorGamut.allCases.map { g in
                .object(["id": .string(g.rawValue), "displayName": .string(g.displayName), "description": .string(g.description)])
            }),
            "supportedTIFFCompressions": .array(TIFFCompression.allCases.map { c in
                .object(["id": .string(c.rawValue), "displayName": .string(c.displayName)])
            }),
            "supportedResolutionLimits": .array(ExportResolutionLimit.allCases.map { r in
                .object([
                    "id": .string(r.rawValue),
                    "displayName": .string(r.displayName),
                    "maximumPixelSize": r.maximumPixelSize.map { .integer(Int64($0)) } ?? .null,
                ])
            }),
            "supportedLocationModes": .array(["formatSubfolder", "customSubfolder", "sameAsOriginal", "specificFolder"].map(MCPJSONValue.string)),
            "scope": .string("standard-and-advanced-local-image-export"),
        ]
    }

    // MARK: - plan_export

    static func plan(
        arguments: [String: MCPJSONValue],
        facade: MCPAutomationFacade
    ) throws -> [String: MCPJSONValue] {
        let configuration = try facade.authorizationStore.load()
        guard configuration.isEnabled else { throw MCPAuthorizationError.disabled }
        guard Set(arguments.keys).isSubset(of: Set(planProperties.keys)),
              case .array(let rawPaths) = arguments["paths"],
              !rawPaths.isEmpty, rawPaths.count <= maximumPhotos else {
            throw Failure.invalidArguments
        }
        let settings = try EffectiveSettings.resolved(arguments: arguments, authorizationStore: facade.authorizationStore)
        let sdrFormat = ExportFormatSDR(rawValue: settings.sdrFormat) ?? .jpeg
        let hdrFormat = ExportFormatHDR(rawValue: settings.hdrFormat) ?? .jpegGainMap
        let sdrGamut = TargetColorGamut(rawValue: settings.sdrGamut) ?? .sRGB
        let hdrGamut = TargetColorGamut(rawValue: settings.hdrGamut) ?? .displayP3
        let resLimit = ExportResolutionLimit(rawValue: settings.resolutionLimit) ?? .original

        var seenPaths = Set<String>()
        var items: [MCPJSONValue] = []
        var collisionCount = 0
        var hdrCount = 0
        var redactionCount = 0
        var pendingDraftCount = 0
        var gamutNotes: Set<String> = []

        for raw in rawPaths {
            guard let path = raw.stringValue else { throw Failure.invalidArguments }
            let item: MCPJSONValue = try facade.withPhotoSnapshot(path: path) { snapshot in
                let key = snapshot.target.url.path.lowercased()
                guard seenPaths.insert(key).inserted else { throw Failure.invalidArguments }
                let read = try MCPMetadataSnapshotReader.read(snapshot)
                guard !read.resolution.hasXMPConflict else { throw Failure.conflict }
                let cameraRaw = read.resolution.metadata.cameraRaw
                let isHDR = cameraRaw?.hdrEditMode == 1
                if isHDR { hdrCount += 1 }
                let hasRedaction = cameraRaw?.hasActiveRedaction == true
                if hasRedaction { redactionCount += 1 }
                if read.resolution.hasPendingChanges { pendingDraftCount += 1 }

                let (srcWidth, srcHeight) = imageDimensions(from: snapshot.sourceBytes)
                let (outWidth, outHeight) = scaledDimensions(width: srcWidth, height: srcHeight, maxEdge: resLimit.maximumPixelSize)

                let ext = isHDR ? hdrFormat.fileExtension : sdrFormat.fileExtension
                let formatName = isHDR ? hdrFormat.displayName : sdrFormat.displayName
                let effectiveGamut = isHDR ? hdrFormat.effectiveGamut(for: hdrGamut) : sdrGamut
                if isHDR, let note = hdrFormat.gamutFallbackNote(for: hdrGamut) {
                    gamutNotes.insert(note)
                }

                let outputFolder = resolveOutputFolder(
                    sourceURL: snapshot.target.url,
                    isHDR: isHDR,
                    settings: settings,
                    sdrFormat: sdrFormat,
                    hdrFormat: hdrFormat
                )
                let baseName = snapshot.target.url.deletingPathExtension().lastPathComponent
                let candidateFile = outputFolder.appendingPathComponent("\(baseName).\(ext)")
                let exists = FileManager.default.fileExists(atPath: candidateFile.path)
                if exists { collisionCount += 1 }

                return .object([
                    "canonicalPath": .string(snapshot.target.url.path),
                    "rootID": .string(snapshot.target.rootID.uuidString.lowercased()),
                    "sourceRevision": .string(snapshot.sourceRevision),
                    "xmpSidecarRevision": .string(snapshot.xmpSidecarRevision),
                    "appSidecarRevision": .string(snapshot.appSidecarRevision),
                    "isHDR": .bool(isHDR),
                    "hasDevelopEdits": .bool(cameraRaw != nil && cameraRaw?.isEmpty == false),
                    "hasActiveRedaction": .bool(hasRedaction),
                    "hasPendingMetadataDraft": .bool(read.resolution.hasPendingChanges),
                    "format": .string(formatName),
                    "fileExtension": .string(ext),
                    "effectiveGamut": .string(effectiveGamut.rawValue),
                    "sourceWidth": srcWidth.map { .integer(Int64($0)) } ?? .null,
                    "sourceHeight": srcHeight.map { .integer(Int64($0)) } ?? .null,
                    "plannedWidth": outWidth.map { .integer(Int64($0)) } ?? .null,
                    "plannedHeight": outHeight.map { .integer(Int64($0)) } ?? .null,
                    "plannedOutputFolder": .string(outputFolder.path),
                    "plannedOutputPath": .string(candidateFile.path),
                    "destinationExists": .bool(exists),
                ])
            }
            items.append(item)
        }

        guard try facade.authorizationStore.load() == configuration else { throw MCPAuthorizationError.rootChanged }

        var warnings: [String] = [
            "Read-only export plan only. Zero images were rendered or written.",
        ]
        if pendingDraftCount > 0 {
            warnings.append("\(pendingDraftCount) photo(s) have pending IPTC metadata drafts that will be overlaid on exported files.")
        }
        if settings.collisionPolicy == "replaceExisting" && collisionCount > 0 {
            warnings.append("\(collisionCount) existing output file(s) would be replaced under collisionPolicy=replaceExisting.")
        }
        warnings.append(contentsOf: gamutNotes.sorted())

        let result: [String: MCPJSONValue] = [
            "schemaVersion": .integer(1),
            "settings": settings.protocolValue,
            "photoCount": .integer(Int64(items.count)),
            "sdrCount": .integer(Int64(items.count - hdrCount)),
            "hdrCount": .integer(Int64(hdrCount)),
            "redactedPhotoCount": .integer(Int64(redactionCount)),
            "pendingMetadataDraftCount": .integer(Int64(pendingDraftCount)),
            "existingCollisionCount": .integer(Int64(collisionCount)),
            "items": .array(items),
            "planOnly": .bool(true),
            "filesWritten": .integer(0),
            "mutationAuthorized": .bool(false),
            "warnings": .array(warnings.map(MCPJSONValue.string)),
        ]
        guard try JSONEncoder().encode(MCPJSONValue.object(result)).count <= MCPServerConstants.maximumToolResultBytes else {
            throw Failure.outputLimit
        }
        return result
    }

    static func resolveOutputFolder(
        sourceURL: URL,
        isHDR: Bool,
        settings: EffectiveSettings,
        sdrFormat: ExportFormatSDR,
        hdrFormat: ExportFormatHDR
    ) -> URL {
        let sourceFolder = sourceURL.deletingLastPathComponent()
        switch settings.locationMode {
        case "sameAsOriginal":
            return sourceFolder
        case "specificFolder":
            if let dest = settings.destinationPath {
                return URL(fileURLWithPath: dest, isDirectory: true)
            }
            return sourceFolder
        case "customSubfolder":
            return sourceFolder.appendingPathComponent(settings.customSubfolderName, isDirectory: true)
        default:
            let formatName: String
            if isHDR {
                formatName = switch hdrFormat {
                case .jpegGainMap: "JPEG_HDR_Gain_Map"
                case .heic10bit: "HEIC_10bit"
                case .avif10bit: "AVIF_10bit"
                case .avifFFmpeg10bit: "AVIF_FFmpeg_10bit"
                case .jxl: "JPEG_XL"
                case .tiff16bit: "TIFF_16bit"
                case .png16bit: "PNG_16bit"
                }
            } else {
                formatName = switch sdrFormat {
                case .jpeg: "JPEG"
                case .png: "PNG"
                case .tiff: "TIFF"
                case .heic: "HEIC"
                case .avif: "AVIF"
                case .avifFFmpeg: "AVIF_FFmpeg"
                case .jxl: "JPEG_XL"
                }
            }
            return sourceFolder.appendingPathComponent("Edited_\(formatName)", isDirectory: true)
        }
    }

    private static func imageDimensions(from data: Data) -> (Int?, Int?) {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              w > 0, h > 0 else {
            return (nil, nil)
        }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if (5...8).contains(orientation) { return (h, w) }
        return (w, h)
    }

    private static func scaledDimensions(width: Int?, height: Int?, maxEdge: Int?) -> (Int?, Int?) {
        guard let w = width, let h = height else { return (nil, nil) }
        guard let cap = maxEdge else { return (w, h) }
        let longest = max(w, h)
        guard longest > cap else { return (w, h) }
        let scale = Double(cap) / Double(longest)
        return (max(1, Int((Double(w) * scale).rounded())), max(1, Int((Double(h) * scale).rounded())))
    }
}

/// Durable coordination store for helper-submitted Export review intents.
/// Approval and image rendering occur exclusively inside the running Photo Agent app.
nonisolated final class MCPExportReviewRequestStore: Sendable {
    enum Failure: String, Error, Equatable, LocalizedError {
        case invalidArguments = "invalid_arguments"
        case unknownRequest = "unknown_export_review_request"
        case conflictingRequest = "conflicting_export_review_request"
        case staleEpoch = "stale_export_review_request_epoch"
        case expiredRequest = "expired_export_review_request"
        case invalidTransition = "invalid_export_review_request_transition"
        case capacity = "export_review_request_capacity"
        case invalidStorage = "invalid_export_review_request_storage"
        case storageUnavailable = "export_review_request_storage_unavailable"

        var errorDescription: String? {
            switch self {
            case .invalidArguments: "Provide canonical lowercase requestID/requestEpoch, 1–64 authorized photo paths, and valid export options."
            case .unknownRequest: "The export review request is not retained."
            case .conflictingRequest: "This request identifier already names a different export request."
            case .staleEpoch: "Refresh export review capacity and use its current requestEpoch."
            case .expiredRequest: "This export review request expired. Submit a fresh request."
            case .invalidTransition: "This export review request cannot enter the requested state."
            case .capacity: "The bounded export review request archive is full."
            case .invalidStorage: "The export review request archive could not be verified."
            case .storageUnavailable: "Private export review request storage is unavailable."
            }
        }
    }

    enum State: String, Codable, Sendable { case awaitingReview, cancelled, admitted, linked }

    struct Intent: Codable, Equatable, Sendable {
        let canonicalPaths: [String]
        let settings: MCPExportPlanning.EffectiveSettings
        let hdrCount: Int
        let existingCollisionCount: Int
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
                "hdrCount": .integer(Int64(intent.hdrCount)),
                "existingCollisionCount": .integer(Int64(intent.existingCollisionCount)),
                "paths": .array(intent.canonicalPaths.map(MCPJSONValue.string)),
                "settings": intent.settings.protocolValue,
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
        return base.appendingPathComponent("Aagedal Photo Agent/Automation/.aagedal-photo-agent-export-review-requests", isDirectory: true)
    }

    static var requestProperties: [String: MCPJSONValue] {
        var props = MCPExportPlanning.planProperties
        props["requestID"] = .object(["type": .string("string"), "format": .string("uuid")])
        props["requestEpoch"] = .object(["type": .string("string"), "format": .string("uuid")])
        return props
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

    func records() throws -> [Record] { try transaction(readOnly: true) { $0.records } }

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
        facade: MCPAutomationFacade
    ) throws -> Record {
        let planArgs = arguments.filter { !["requestID", "requestEpoch"].contains($0.key) }
        guard case .array(let rawPaths) = planArgs["paths"],
              !rawPaths.isEmpty, rawPaths.count <= MCPExportPlanning.maximumPhotos else {
            throw Failure.invalidArguments
        }
        let settings = try MCPExportPlanning.EffectiveSettings.resolved(
            arguments: planArgs,
            authorizationStore: facade.authorizationStore
        )
        var canonicalPaths: [String] = []
        var seen = Set<String>()
        for raw in rawPaths {
            guard let p = raw.stringValue else { throw Failure.invalidArguments }
            let target = try facade.authorizationStore.authorizeExistingPath(p)
            guard !target.isDirectory,
                  MCPPhotoFormatCatalog.fileExtensions.contains(target.url.pathExtension.lowercased()),
                  seen.insert(target.url.path.lowercased()).inserted else {
                throw Failure.invalidArguments
            }
            canonicalPaths.append(target.url.path)
        }

        do {
            let existing = try inspect(requestID, requestEpoch: requestEpoch)
            guard existing.intent.canonicalPaths == canonicalPaths,
                  existing.intent.settings == settings else { throw Failure.conflictingRequest }
            return existing
        } catch Failure.unknownRequest {}

        let planned = try MCPExportPlanning.plan(arguments: planArgs, facade: facade)
        guard case .integer(let hdrCount) = planned["hdrCount"],
              case .integer(let collisions) = planned["existingCollisionCount"] else {
            throw Failure.invalidArguments
        }

        let now = clock()
        let intent = Intent(
            canonicalPaths: canonicalPaths,
            settings: settings,
            hdrCount: Int(hdrCount),
            existingCollisionCount: Int(collisions),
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
                      existing.intent.settings == settings else { throw Failure.conflictingRequest }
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

    func admitAndLink(_ requestID: UUID, requestEpoch: UUID, operationID: UUID) throws -> Record {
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
