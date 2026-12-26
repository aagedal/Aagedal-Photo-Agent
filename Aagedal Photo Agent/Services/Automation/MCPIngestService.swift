import CryptoKit
import Darwin
import Foundation
import ImageIO

/// Read-only ingest source inspection and preflight planning for MCP clients.
/// Never copies files, creates directories, or writes ledgers. Execution requires an
/// explicit review request approved in Photo Agent's Settings → Automation.
nonisolated enum MCPIngestPreflight {
    enum Failure: String, LocalizedError, Sendable {
        case invalidArguments = "invalid_arguments"
        case overlappingPaths = "ingest_overlapping_paths"
        case emptySource = "ingest_source_empty"
        case limitExceeded = "ingest_limit_exceeded"
        case missionNotFound = "mission_not_found"
        case outputLimit = "result_too_large"

        var errorDescription: String? {
            switch self {
            case .invalidArguments:
                "Provide authorized source/destination folder paths and valid ingest options."
            case .overlappingPaths:
                "Destination and backup paths must be distinct from and outside the source folder."
            case .emptySource:
                "No supported photos matching the selected file type filter were found in the source folder."
            case .limitExceeded:
                "The source folder exceeds the bounded MCP inspection limit (10,000 files)."
            case .missionNotFound:
                "The specified missionID was not found in Planning. Call list_missions to inspect available missions."
            case .outputLimit:
                "The ingest preflight result exceeded the output limit."
            }
        }
    }

    static let maximumFiles = 10_000

    struct Options: Codable, Equatable, Sendable {
        let sourcePath: String
        let destinationBasePath: String
        let title: String
        let fileTypeFilter: String
        let conflictPolicy: String
        let dateFolderGrouping: String
        let createSubFolders: Bool
        let skipPreviouslyImported: Bool
        let verificationMode: String
        let autoDraftMode: String
        let autoFaceScan: Bool
        let missionID: String?
        let backupDestinationPaths: [String]

        static let planProperties: [String: MCPJSONValue] = [
            "sourcePath": .object(["type": .string("string"), "description": .string("Absolute canonical path to an authorized source folder or memory card.")]),
            "destinationBasePath": .object(["type": .string("string"), "description": .string("Absolute canonical path to an authorized destination library root.")]),
            "title": .object(["type": .string("string"), "maxLength": .integer(128), "description": .string("Optional shoot title appended to date folders (e.g. '2026-06-15 – Match').")]),
            "fileTypeFilter": .object(["type": .string("string"), "enum": .array([.string("both"), .string("rawOnly"), .string("jpegOnly")])]),
            "conflictPolicy": .object(["type": .string("string"), "enum": .array([.string("renameWithSuffix"), .string("skipExisting"), .string("overwrite")])]),
            "dateFolderGrouping": .object(["type": .string("string"), "enum": .array([.string("none"), .string("year"), .string("month")])]),
            "createSubFolders": .object(["type": .string("boolean"), "description": .string("Separate RAW and JPEG into subfolders when both are imported (default true).")]),
            "skipPreviouslyImported": .object(["type": .string("boolean"), "description": .string("Check destination import ledger and skip already-imported files (default true).")]),
            "verificationMode": .object(["type": .string("string"), "enum": .array([.string("on"), .string("off")]), "description": .string("SHA-256 copy verification (default 'on').")]),
            "autoDraftMode": .object(["type": .string("string"), "enum": .array([.string("off"), .string("fast"), .string("advanced")])]),
            "autoFaceScan": .object(["type": .string("boolean")]),
            "missionID": .object(["type": .string("string"), "format": .string("uuid"), "description": .string("Optional Planned Mission UUID from list_missions to attach on ingest.")]),
            "backupDestinationPaths": .object([
                "type": .string("array"),
                "maxItems": .integer(4),
                "items": .object(["type": .string("string")]),
                "description": .string("Optional authorized mirror backup destination roots."),
            ]),
        ]

        init(arguments: [String: MCPJSONValue], authorizationStore: MCPAuthorizationStore) throws {
            let allowed = Set(Self.planProperties.keys)
            guard Set(arguments.keys).isSubset(of: allowed),
                  let rawSource = arguments["sourcePath"]?.stringValue,
                  let rawDest = arguments["destinationBasePath"]?.stringValue else {
                throw Failure.invalidArguments
            }
            let sourceTarget = try authorizationStore.authorizeExistingPath(rawSource)
            let destTarget = try authorizationStore.authorizeExistingPath(rawDest)
            guard sourceTarget.isDirectory, destTarget.isDirectory else { throw Failure.invalidArguments }
            guard !Self.pathsOverlap(source: sourceTarget.url, destination: destTarget.url) else {
                throw Failure.overlappingPaths
            }

            var backups: [String] = []
            var claimedRoots: [URL] = [sourceTarget.url, destTarget.url]
            if let rawBackups = arguments["backupDestinationPaths"] {
                guard case .array(let items) = rawBackups, items.count <= 4 else { throw Failure.invalidArguments }
                for item in items {
                    guard let path = item.stringValue else { throw Failure.invalidArguments }
                    let target = try authorizationStore.authorizeExistingPath(path)
                    guard target.isDirectory else { throw Failure.invalidArguments }
                    guard !claimedRoots.contains(where: { Self.pathsOverlap(source: $0, destination: target.url) }) else {
                        throw Failure.overlappingPaths
                    }
                    claimedRoots.append(target.url)
                    backups.append(target.url.path)
                }
            }

            let title: String
            if let rawTitle = arguments["title"] {
                guard let str = rawTitle.stringValue, str.count <= 128, !str.contains("\0"),
                      !str.contains("/"), !str.contains("\\"),
                      !str.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                    throw Failure.invalidArguments
                }
                title = str.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                title = ""
            }

            func enumArg(_ key: String, allowed: [String], defaultValue: String) throws -> String {
                guard let raw = arguments[key] else { return defaultValue }
                guard let str = raw.stringValue, allowed.contains(str) else { throw Failure.invalidArguments }
                return str
            }
            func boolArg(_ key: String, defaultValue: Bool) throws -> Bool {
                guard let raw = arguments[key] else { return defaultValue }
                guard case .bool(let flag) = raw else { throw Failure.invalidArguments }
                return flag
            }

            let missionID: String?
            if let rawMission = arguments["missionID"] {
                guard let str = rawMission.stringValue, let uuid = UUID(uuidString: str) else {
                    throw Failure.invalidArguments
                }
                missionID = uuid.uuidString.lowercased()
            } else {
                missionID = nil
            }

            self.sourcePath = sourceTarget.url.path
            self.destinationBasePath = destTarget.url.path
            self.title = title
            self.fileTypeFilter = try enumArg("fileTypeFilter", allowed: ["both", "rawOnly", "jpegOnly"], defaultValue: "both")
            self.conflictPolicy = try enumArg("conflictPolicy", allowed: ["renameWithSuffix", "skipExisting", "overwrite"], defaultValue: "renameWithSuffix")
            self.dateFolderGrouping = try enumArg("dateFolderGrouping", allowed: ["none", "year", "month"], defaultValue: "none")
            self.createSubFolders = try boolArg("createSubFolders", defaultValue: true)
            self.skipPreviouslyImported = try boolArg("skipPreviouslyImported", defaultValue: true)
            self.verificationMode = try enumArg("verificationMode", allowed: ["on", "off"], defaultValue: "on")
            self.autoDraftMode = try enumArg("autoDraftMode", allowed: ["off", "fast", "advanced"], defaultValue: "off")
            self.autoFaceScan = try boolArg("autoFaceScan", defaultValue: false)
            self.missionID = missionID
            self.backupDestinationPaths = backups
        }

        private static func normalizedComponents(of url: URL) -> [String] {
            let posix = Locale(identifier: "en_US_POSIX")
            return url.standardizedFileURL.resolvingSymlinksInPath().pathComponents.map {
                $0.precomposedStringWithCanonicalMapping.lowercased(with: posix)
            }
        }

        static func pathsOverlap(source: URL, destination: URL) -> Bool {
            let s = normalizedComponents(of: source)
            let d = normalizedComponents(of: destination)
            if s == d { return true }
            if d.count > s.count && Array(d.prefix(s.count)) == s { return true }
            if s.count > d.count && Array(s.prefix(d.count)) == d { return true }
            return false
        }

        var protocolValue: MCPJSONValue {
            .object([
                "sourcePath": .string(sourcePath),
                "destinationBasePath": .string(destinationBasePath),
                "title": .string(title),
                "fileTypeFilter": .string(fileTypeFilter),
                "conflictPolicy": .string(conflictPolicy),
                "dateFolderGrouping": .string(dateFolderGrouping),
                "createSubFolders": .bool(createSubFolders),
                "skipPreviouslyImported": .bool(skipPreviouslyImported),
                "verificationMode": .string(verificationMode),
                "autoDraftMode": .string(autoDraftMode),
                "autoFaceScan": .bool(autoFaceScan),
                "missionID": missionID.map(MCPJSONValue.string) ?? .null,
                "backupDestinationPaths": .array(backupDestinationPaths.map(MCPJSONValue.string)),
            ])
        }
    }

    static var inspectProperties: [String: MCPJSONValue] {
        [
            "sourcePath": .object(["type": .string("string"), "description": .string("Absolute canonical path to an explicitly authorized source folder or memory card.")]),
            "fileTypeFilter": .object(["type": .string("string"), "enum": .array([.string("both"), .string("rawOnly"), .string("jpegOnly")])]),
            "maxFiles": .object(["type": .string("integer"), "minimum": .integer(1), "maximum": .integer(Int64(maximumFiles))]),
        ]
    }

    private struct DiscoveredFile {
        let url: URL
        let name: String
        let byteCount: Int64
        let isRAW: Bool
        let isWAV: Bool
        let captureDate: Date
        let dateFolderName: String
    }

    private struct LedgerEntry: Decodable {
        let name: String
        let size: Int64
        let quickHash: String
        let destination: String
        let finished: Bool?
    }

    // MARK: - inspect_ingest_source

    static func inspectSource(
        arguments: [String: MCPJSONValue],
        authorizationStore: MCPAuthorizationStore,
        planningLibrary: MCPPlanningLibrary
    ) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled else { throw MCPAuthorizationError.disabled }
        guard Set(arguments.keys).isSubset(of: Set(inspectProperties.keys)),
              let rawSource = arguments["sourcePath"]?.stringValue else {
            throw Failure.invalidArguments
        }
        let filter: String
        if let rawFilter = arguments["fileTypeFilter"] {
            guard let s = rawFilter.stringValue, ["both", "rawOnly", "jpegOnly"].contains(s) else {
                throw Failure.invalidArguments
            }
            filter = s
        } else {
            filter = "both"
        }
        let maxFiles: Int
        if let rawMax = arguments["maxFiles"] {
            guard case .integer(let n) = rawMax, (1...Int64(maximumFiles)).contains(n) else {
                throw Failure.invalidArguments
            }
            maxFiles = Int(n)
        } else {
            maxFiles = 5_000
        }

        let target = try authorizationStore.authorizeExistingPath(rawSource)
        guard target.isDirectory else { throw Failure.invalidArguments }

        let scan = try discoverMedia(in: target, maxFiles: maxFiles, authorizationStore: authorizationStore)
        let matchingImages = scan.images.filter { matchesFilter($0, filter: filter) }

        let grouped = Dictionary(grouping: matchingImages, by: \.dateFolderName)
        let dateGroups: [MCPJSONValue] = grouped.keys.sorted().map { dateStr in
            let files = grouped[dateStr] ?? []
            let times = files.map(\.captureDate)
            let rawCount = files.filter(\.isRAW).count
            let nonRawCount = files.count - rawCount
            let bytes = files.reduce(Int64(0)) { $0 + $1.byteCount }
            var suggestions: [MCPJSONValue] = []
            if let suggested = try? planningLibrary.suggestMissions(arguments: [
                "captureDate": .string(dateStr),
                "captureTimes": .array(Array(times.prefix(64)).map { .string($0.ISO8601Format()) }),
                "limit": .integer(3),
            ]), case .array(let items) = suggested["suggestions"] {
                suggestions = items
            }
            return .object([
                "captureDate": .string(dateStr),
                "imageCount": .integer(Int64(files.count)),
                "rawCount": .integer(Int64(rawCount)),
                "nonRawCount": .integer(Int64(nonRawCount)),
                "totalBytes": .integer(bytes),
                "earliestCapture": times.min().map { .string($0.ISO8601Format()) } ?? .null,
                "latestCapture": times.max().map { .string($0.ISO8601Format()) } ?? .null,
                "suggestedMissions": .array(suggestions),
            ])
        }

        guard try authorizationStore.load() == configuration else { throw MCPAuthorizationError.rootChanged }

        return [
            "schemaVersion": .integer(1),
            "canonicalPath": .string(target.url.path),
            "rootID": .string(target.rootID.uuidString.lowercased()),
            "fileTypeFilter": .string(filter),
            "totalSupportedImages": .integer(Int64(scan.images.count)),
            "filteredImageCount": .integer(Int64(matchingImages.count)),
            "rawCount": .integer(Int64(matchingImages.filter(\.isRAW).count)),
            "nonRawCount": .integer(Int64(matchingImages.filter { !$0.isRAW }.count)),
            "wavVoiceMemoCount": .integer(Int64(scan.wavFiles.count)),
            "totalFilteredBytes": .integer(matchingImages.reduce(Int64(0)) { $0 + $1.byteCount }),
            "truncated": .bool(scan.truncated),
            "dateGroups": .array(dateGroups),
            "readOnly": .bool(true),
        ]
    }

    // MARK: - plan_ingest

    static func plan(
        arguments: [String: MCPJSONValue],
        authorizationStore: MCPAuthorizationStore,
        planningLibrary: MCPPlanningLibrary
    ) throws -> [String: MCPJSONValue] {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled else { throw MCPAuthorizationError.disabled }
        let options = try Options(arguments: arguments, authorizationStore: authorizationStore)

        var missionSummary: MCPJSONValue = .null
        if let missionID = options.missionID {
            do {
                let detail = try planningLibrary.getMission(arguments: ["missionID": .string(missionID)])
                missionSummary = .object([
                    "missionID": detail["missionID"] ?? .string(missionID),
                    "displayTitle": detail["displayTitle"] ?? .string(""),
                    "startDate": detail["startDate"] ?? .null,
                    "endDate": detail["endDate"] ?? .null,
                ])
            } catch {
                throw Failure.missionNotFound
            }
        }

        let sourceTarget = try authorizationStore.authorizeExistingPath(options.sourcePath)
        let destURL = URL(fileURLWithPath: options.destinationBasePath, isDirectory: true)
        let scan = try discoverMedia(in: sourceTarget, maxFiles: maximumFiles, authorizationStore: authorizationStore)
        let matchingImages = scan.images.filter { matchesFilter($0, filter: options.fileTypeFilter) }
        guard !matchingImages.isEmpty else { throw Failure.emptySource }

        let ledgerIndex = options.skipPreviouslyImported ? loadLedgerIndex(destinationBase: destURL) : [:]
        var previouslyImportedCount = 0
        var newFiles: [DiscoveredFile] = []
        for file in matchingImages {
            try Task.checkCancellation()
            if options.skipPreviouslyImported,
               isPreviouslyImported(file: file, ledgerIndex: ledgerIndex, destinationBase: destURL) {
                previouslyImportedCount += 1
            } else {
                newFiles.append(file)
            }
        }

        let grouped = Dictionary(grouping: newFiles, by: \.dateFolderName)
        var plannedFolders: [MCPJSONValue] = []
        var collisionCount = 0

        for dateStr in grouped.keys.sorted() {
            let files = grouped[dateStr] ?? []
            let folderURL = resolvedDateFolderURL(
                base: destURL,
                dateString: dateStr,
                title: options.title,
                grouping: options.dateFolderGrouping
            )
            let hasBoth = files.contains(where: \.isRAW) && files.contains(where: { !$0.isRAW })
            let useSubfolders = options.createSubFolders && hasBoth
            var folderCollisions = 0
            for file in files {
                let targetDir = useSubfolders
                    ? folderURL.appendingPathComponent(file.isRAW ? "RAW" : "JPEG", isDirectory: true)
                    : folderURL
                let candidate = targetDir.appendingPathComponent(file.name)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    folderCollisions += 1
                }
            }
            collisionCount += folderCollisions
            plannedFolders.append(.object([
                "captureDate": .string(dateStr),
                "plannedFolderPath": .string(folderURL.path),
                "folderExists": .bool(FileManager.default.fileExists(atPath: folderURL.path)),
                "fileCount": .integer(Int64(files.count)),
                "rawCount": .integer(Int64(files.filter(\.isRAW).count)),
                "nonRawCount": .integer(Int64(files.filter { !$0.isRAW }.count)),
                "totalBytes": .integer(files.reduce(Int64(0)) { $0 + $1.byteCount }),
                "usesRAWJPEGSubfolders": .bool(useSubfolders),
                "existingCollisions": .integer(Int64(folderCollisions)),
            ]))
        }

        let bytesToCopy = newFiles.reduce(Int64(0)) { $0 + $1.byteCount }
        let availableBytes = (try? destURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage

        var warnings: [String] = [
            "Read-only ingest preflight only. Zero files were copied and zero directories were created.",
        ]
        if let availableBytes, availableBytes < bytesToCopy {
            warnings.append("Destination volume reports less available capacity (\(availableBytes) bytes) than the planned copy size (\(bytesToCopy) bytes).")
        }
        if options.conflictPolicy == "overwrite" && collisionCount > 0 {
            warnings.append("\(collisionCount) existing destination file(s) would be overwritten under conflictPolicy=overwrite.")
        }
        if scan.truncated {
            warnings.append("Source folder reached the 10,000-file inspection bound.")
        }

        guard try authorizationStore.load() == configuration else { throw MCPAuthorizationError.rootChanged }

        let result: [String: MCPJSONValue] = [
            "schemaVersion": .integer(1),
            "options": options.protocolValue,
            "mission": missionSummary,
            "totalFilteredImages": .integer(Int64(matchingImages.count)),
            "previouslyImportedCount": .integer(Int64(previouslyImportedCount)),
            "newImagesToCopy": .integer(Int64(newFiles.count)),
            "wavVoiceMemoCount": .integer(Int64(scan.wavFiles.count)),
            "bytesToCopy": .integer(bytesToCopy),
            "destinationAvailableBytes": availableBytes.map(MCPJSONValue.integer) ?? .null,
            "existingCollisionCount": .integer(Int64(collisionCount)),
            "plannedFolders": .array(plannedFolders),
            "preflightOnly": .bool(true),
            "filesCopied": .integer(0),
            "mutationAuthorized": .bool(false),
            "warnings": .array(warnings.map(MCPJSONValue.string)),
        ]
        guard try JSONEncoder().encode(MCPJSONValue.object(result)).count <= MCPServerConstants.maximumToolResultBytes else {
            throw Failure.outputLimit
        }
        return result
    }

    // MARK: - Helpers

    private static func matchesFilter(_ file: DiscoveredFile, filter: String) -> Bool {
        switch filter {
        case "rawOnly": return file.isRAW
        case "jpegOnly": return !file.isRAW
        default: return true
        }
    }

    static func resolvedDateFolderURL(base: URL, dateString: String, title: String, grouping: String) -> URL {
        let leafName = title.isEmpty ? dateString : "\(dateString) \u{2013} \(title)"
        let parts = dateString.split(separator: "-")
        switch grouping {
        case "year" where parts.count == 3:
            return base
                .appendingPathComponent(String(parts[0]), isDirectory: true)
                .appendingPathComponent(leafName, isDirectory: true)
        case "month" where parts.count == 3:
            return base
                .appendingPathComponent(String(parts[0]), isDirectory: true)
                .appendingPathComponent(String(parts[1]), isDirectory: true)
                .appendingPathComponent(leafName, isDirectory: true)
        default:
            return base.appendingPathComponent(leafName, isDirectory: true)
        }
    }

    private struct DiscoveryResult {
        let images: [DiscoveredFile]
        let wavFiles: [URL]
        let truncated: Bool
    }

    private static func discoverMedia(
        in target: MCPAuthorizedTarget,
        maxFiles: Int,
        authorizationStore: MCPAuthorizationStore
    ) throws -> DiscoveryResult {
        guard let enumerator = FileManager.default.enumerator(
            at: target.url,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isAliasFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            throw Failure.invalidArguments
        }

        let exifParser = DateFormatter()
        exifParser.locale = Locale(identifier: "en_US_POSIX")
        exifParser.dateFormat = "yyyy:MM:dd HH:mm:ss"

        let dayFormatter = DateFormatter()
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.dateFormat = "yyyy-MM-dd"

        var images: [DiscoveredFile] = []
        var wavFiles: [URL] = []
        var scannedCount = 0
        var truncated = false

        while let url = enumerator.nextObject() as? URL {
            try Task.checkCancellation()
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isAliasFileKey, .fileSizeKey, .contentModificationDateKey])
            guard values?.isSymbolicLink != true, values?.isAliasFile != true, values?.isRegularFile == true else { continue }
            let ext = url.pathExtension.lowercased()
            let isImage = MCPPhotoFormatCatalog.fileExtensions.contains(ext)
            let isWAV = ext == "wav"
            guard isImage || isWAV else { continue }
            if scannedCount >= maxFiles {
                truncated = true
                break
            }
            scannedCount += 1
            guard (try? authorizationStore.authorizeExistingPath(url.path)) != nil else { continue }
            if isWAV {
                wavFiles.append(url)
                continue
            }
            let size = Int64(values?.fileSize ?? 0)
            let isRAW = MCPPhotoFormatCatalog.rawExtensions.contains(ext)
            var captureDate: Date?
            if let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
               let props = CGImageSourceCopyPropertiesAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary) as? [CFString: Any],
               let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
               let raw = (exif[kCGImagePropertyExifDateTimeOriginal] as? String) ?? (exif[kCGImagePropertyExifDateTimeDigitized] as? String) {
                captureDate = exifParser.date(from: raw)
            }
            let resolvedDate = captureDate ?? values?.contentModificationDate ?? Date()
            images.append(DiscoveredFile(
                url: url,
                name: url.lastPathComponent,
                byteCount: size,
                isRAW: isRAW,
                isWAV: false,
                captureDate: resolvedDate,
                dateFolderName: dayFormatter.string(from: resolvedDate)
            ))
        }
        return DiscoveryResult(images: images, wavFiles: wavFiles, truncated: truncated)
    }

    private static func loadLedgerIndex(destinationBase: URL) -> [String: [LedgerEntry]] {
        let ledgerURL = destinationBase.appendingPathComponent(".aagedal_import_ledger.jsonl")
        let fd = Darwin.open(ledgerURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return [:] }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1,
              st.st_size > 0, st.st_size <= 33_554_432,
              let data = try? handle.read(upToCount: 33_554_433), data.count <= 33_554_432 else {
            return [:]
        }
        let decoder = JSONDecoder()
        var entries: [LedgerEntry] = []
        for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            if let entry = try? decoder.decode(LedgerEntry.self, from: Data(line)) {
                entries.append(entry)
            }
        }
        // Keep only the latest entry per destination path, matching PreviousImportDetector.
        var latestByDest: [String: LedgerEntry] = [:]
        for entry in entries {
            let key = entry.destination.precomposedStringWithCanonicalMapping.lowercased()
            latestByDest[key] = entry
        }
        var byKey: [String: [LedgerEntry]] = [:]
        for entry in latestByDest.values where entry.finished != false {
            let key = entry.name.precomposedStringWithCanonicalMapping.lowercased() + "|\(entry.size)"
            byKey[key, default: []].append(entry)
        }
        return byKey
    }

    private static func isPreviouslyImported(
        file: DiscoveredFile,
        ledgerIndex: [String: [LedgerEntry]],
        destinationBase: URL
    ) -> Bool {
        let key = file.name.precomposedStringWithCanonicalMapping.lowercased() + "|\(file.byteCount)"
        guard let candidates = ledgerIndex[key], !candidates.isEmpty else { return false }
        guard let hash = try? HashStream.quickHashFile(at: file.url) else { return false }
        let hex = hash.map { String(format: "%02x", $0) }.joined()
        let canonicalBase = destinationBase.standardizedFileURL.resolvingSymlinksInPath()
        let basePrefix = canonicalBase.path.hasSuffix("/") ? canonicalBase.path : canonicalBase.path + "/"
        for entry in candidates where entry.quickHash == hex {
            guard Self.isSafeRelativeLedgerPath(entry.destination) else { continue }
            let candidate = canonicalBase.appendingPathComponent(entry.destination).standardizedFileURL
            guard candidate.path.hasPrefix(basePrefix) else { continue }
            var st = stat()
            // `lstat` rejects symlinks without following them outside `destinationBase`.
            guard lstat(candidate.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  candidate.resolvingSymlinksInPath().path.hasPrefix(basePrefix) else { continue }
            return true
        }
        return false
    }

    static func isSafeRelativeLedgerPath(_ relativePath: String) -> Bool {
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.contains("\0"),
              !relativePath.contains("\\") else { return false }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        return !components.contains { $0 == ".." || $0 == "." || $0.isEmpty }
    }
}

/// Durable coordination store for helper-submitted Ingest review intents.
/// Approval and file copying occur exclusively inside the running Photo Agent app.
nonisolated final class MCPIngestReviewRequestStore: Sendable {
    enum Failure: String, Error, Equatable, LocalizedError {
        case invalidArguments = "invalid_arguments"
        case unknownRequest = "unknown_ingest_review_request"
        case conflictingRequest = "conflicting_ingest_review_request"
        case staleEpoch = "stale_ingest_review_request_epoch"
        case expiredRequest = "expired_ingest_review_request"
        case invalidTransition = "invalid_ingest_review_request_transition"
        case capacity = "ingest_review_request_capacity"
        case invalidStorage = "invalid_ingest_review_request_storage"
        case storageUnavailable = "ingest_review_request_storage_unavailable"

        var errorDescription: String? {
            switch self {
            case .invalidArguments: "Provide canonical lowercase requestID/requestEpoch and valid ingest plan arguments."
            case .unknownRequest: "The ingest review request is not retained."
            case .conflictingRequest: "This request identifier already names a different ingest intent."
            case .staleEpoch: "Refresh ingest review capacity and use its current requestEpoch."
            case .expiredRequest: "This ingest review request expired. Submit a fresh request."
            case .invalidTransition: "This ingest review request cannot enter the requested state."
            case .capacity: "The bounded ingest review request archive is full."
            case .invalidStorage: "The ingest review request archive could not be verified."
            case .storageUnavailable: "Private ingest review request storage is unavailable."
            }
        }
    }

    enum State: String, Codable, Sendable { case awaitingReview, cancelled, admitted, linked }

    struct Intent: Codable, Equatable, Sendable {
        let options: MCPIngestPreflight.Options
        let newImagesToCopy: Int
        let previouslyImportedCount: Int
        let bytesToCopy: Int64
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
                "options": intent.options.protocolValue,
                "newImagesToCopy": .integer(Int64(intent.newImagesToCopy)),
                "previouslyImportedCount": .integer(Int64(intent.previouslyImportedCount)),
                "bytesToCopy": .integer(intent.bytesToCopy),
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
        return base.appendingPathComponent("Aagedal Photo Agent/Automation/.aagedal-photo-agent-ingest-review-requests", isDirectory: true)
    }

    static var requestProperties: [String: MCPJSONValue] {
        var props = MCPIngestPreflight.Options.planProperties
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
        authorizationStore: MCPAuthorizationStore,
        planningLibrary: MCPPlanningLibrary
    ) throws -> Record {
        let planArgs = arguments.filter { !["requestID", "requestEpoch"].contains($0.key) }
        let options = try MCPIngestPreflight.Options(arguments: planArgs, authorizationStore: authorizationStore)

        do {
            let existing = try inspect(requestID, requestEpoch: requestEpoch)
            guard existing.intent.options == options else { throw Failure.conflictingRequest }
            return existing
        } catch Failure.unknownRequest {}

        let preflight = try MCPIngestPreflight.plan(
            arguments: planArgs,
            authorizationStore: authorizationStore,
            planningLibrary: planningLibrary
        )
        guard case .integer(let newImages) = preflight["newImagesToCopy"],
              case .integer(let skipped) = preflight["previouslyImportedCount"],
              case .integer(let bytes) = preflight["bytesToCopy"] else {
            throw Failure.invalidArguments
        }

        let now = clock()
        let intent = Intent(
            options: options,
            newImagesToCopy: Int(newImages),
            previouslyImportedCount: Int(skipped),
            bytesToCopy: bytes,
            preparedAt: now,
            expiresAt: now.addingTimeInterval(Self.lifetime)
        )
        let digest = try Self.intentDigest(intent)
        return try transaction { archive in
            let id = requestID.uuidString.lowercased()
            let epoch = requestEpoch.uuidString.lowercased()
            if let existing = archive.records.first(where: { $0.requestID == id }) {
                guard existing.requestEpoch == epoch else { throw Failure.staleEpoch }
                guard existing.intent.options == options else { throw Failure.conflictingRequest }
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
