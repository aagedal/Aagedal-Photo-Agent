import Foundation
import CryptoKit
import UniformTypeIdentifiers

extension UTType {
    /// Portable Image Analysis Project. The payload is an ordinary ZIP archive.
    static let photoIntelligenceProject = UTType(
        exportedAs: "com.aagedal.photo-intelligence-project",
        conformingTo: .zip
    )
}

/// Creates and restores portable Image Analysis Projects (`.pint`).
///
/// Archives contain the images in the working folder, their XMP sidecars, and the
/// folder-local Photo Agent documents needed to continue an investigation. A manifest
/// records every payload file and its SHA-256 so import can validate the complete archive
/// before writing anything into the chosen destination.
nonisolated enum ImageAnalysisProjectArchive {
    static let currentSchemaVersion = 1

    nonisolated enum FileKind: String, Codable, Sendable {
        case image
        case xmpSidecar
        case analysisMetadata
        case photoMetadata
        case developVersionMetadata
    }

    nonisolated struct Manifest: Codable, Equatable, Sendable {
        nonisolated struct File: Codable, Equatable, Sendable {
            let path: String
            let kind: FileKind
            let byteCount: Int64
            let sha256: String
        }

        let schemaVersion: Int
        let projectID: UUID
        let title: String
        let exportedAt: Date
        let exportedByAppVersion: String
        let exportedByAppBuild: String
        let files: [File]
    }

    nonisolated struct Preview: Equatable, Sendable {
        let title: String
        let exportedAt: Date
        let imageCount: Int
        let fileCount: Int
    }

    nonisolated enum ArchiveError: LocalizedError, Equatable, Sendable {
        case noImages
        case sourceOutsideWorkingFolder(String)
        case invalidSource(String)
        case archiveCommandFailed(Int32)
        case manifestMissing
        case malformedManifest(String)
        case unsupportedSchemaVersion(Int)
        case unsafePath(String)
        case missingPayloadFile(String)
        case unexpectedPayloadFile(String)
        case fileSizeMismatch(String)
        case checksumMismatch(String)
        case destinationNotEmpty

        var errorDescription: String? {
            switch self {
            case .noImages:
                "The working folder has no images to export."
            case .sourceOutsideWorkingFolder(let name):
                "\(name) is outside the working folder, so it can't be included."
            case .invalidSource(let name):
                "\(name) can't be included because it isn't a normal file (for example, it's an alias)."
            case .archiveCommandFailed(let status):
                "The archive couldn't be created or opened (error \(status)). Check that there is enough disk space, then try again."
            case .manifestMissing:
                "This file isn't a Photo Agent analysis archive."
            case .malformedManifest(let reason):
                "The archive is damaged and can't be opened. \(reason)"
            case .unsupportedSchemaVersion(let version):
                "This archive was made by a newer version of Photo Agent (format \(version)). Update Photo Agent to open it."
            case .unsafePath(let path):
                "A file path in the archive (\(path)) points outside it, so it can't be used."
            case .missingPayloadFile(let path):
                "The archive is incomplete: \(path) is missing."
            case .unexpectedPayloadFile(let path):
                "The archive contains an unexpected file (\(path)), so it wasn't opened."
            case .fileSizeMismatch(let path):
                "\(path) in the archive is damaged or incomplete."
            case .checksumMismatch(let path):
                "\(path) in the archive is damaged or was changed."
            case .destinationNotEmpty:
                "Choose a new or empty folder for the imported project."
            }
        }
    }

    private static let payloadDirectoryName = "payload"
    private static let manifestFileName = "manifest.json"
    private static let metadataDirectories: [(name: String, kind: FileKind)] = [
        (".photo_analysis", .analysisMetadata),
        (MetadataSidecarService.sidecarDirectoryName, .photoMetadata),
        (".photo_versions", .developVersionMetadata),
    ]

    private static let service = ImageAnalysisProjectArchiveService.shared

    /// `analysisCases` and `folderMapDocument` are the Analysis repository's current documents for
    /// the folder. They are written into the archive's `.photo_analysis` ahead of the folder copy,
    /// so cases and folder maps kept in Application Support for a read-only folder are included
    /// and win over any stale folder-local copy at the same path.
    @discardableResult
    static func export(
        sourceFolderURL: URL,
        imageURLs: [URL],
        title: String,
        destinationURL: URL,
        appVersion: String,
        appBuild: String,
        analysisCases: [AnalysisCase] = [],
        folderMapDocument: AnalysisFolderMapDocument? = nil
    ) async throws -> Manifest {
        let commit = try await service.export(ImageAnalysisProjectArchiveExportRequest(
            requestID: UUID(),
            sourceFolderURL: sourceFolderURL,
            imageURLs: imageURLs,
            title: title,
            destinationURL: destinationURL,
            appVersion: appVersion,
            appBuild: appBuild,
            analysisCases: analysisCases,
            folderMapDocument: folderMapDocument
        ))
        return commit.manifest
    }

    static func performExport(
        _ request: ImageAnalysisProjectArchiveExportRequest
    ) throws -> ImageAnalysisProjectArchiveExportCommit {
        try Task.checkCancellation()
        let sourceFolderURL = request.sourceFolderURL
        let imageURLs = request.imageURLs
        let title = request.title
        let destinationURL = request.destinationURL
        let appVersion = request.appVersion
        let appBuild = request.appBuild
        let sourceRoot = sourceFolderURL.resolvingSymlinksInPath().standardizedFileURL
        let images = try normalizedImageURLs(imageURLs, inside: sourceRoot)
        guard !images.isEmpty else { throw ArchiveError.noImages }

        let stagingRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("pint-export-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingRoot) }
        let payloadRoot = stagingRoot.appendingPathComponent(payloadDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: payloadRoot, withIntermediateDirectories: true)

        var entries: [Manifest.File] = []
        for imageURL in images {
            try Task.checkCancellation()
            try stageFile(
                at: imageURL,
                relativePath: imageURL.lastPathComponent,
                kind: .image,
                payloadRoot: payloadRoot,
                entries: &entries
            )

            let xmpURL = imageURL.deletingPathExtension().appendingPathExtension("xmp")
            if FileManager.default.fileExists(atPath: xmpURL.path) {
                try stageFile(
                    at: xmpURL,
                    relativePath: xmpURL.lastPathComponent,
                    kind: .xmpSidecar,
                    payloadRoot: payloadRoot,
                    entries: &entries
                )
            }
        }

        let analysisEncoder = JSONEncoder()
        analysisEncoder.dateEncodingStrategy = .iso8601
        analysisEncoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        for analysisCase in request.analysisCases {
            try Task.checkCancellation()
            try stageData(
                analysisEncoder.encode(analysisCase),
                relativePath: ".photo_analysis/cases/\(analysisCase.id.uuidString.lowercased()).analysis.json",
                kind: .analysisMetadata,
                payloadRoot: payloadRoot,
                entries: &entries
            )
        }
        if let folderMapDocument = request.folderMapDocument {
            try stageData(
                analysisEncoder.encode(folderMapDocument),
                relativePath: ".photo_analysis/folder-map.analysis.json",
                kind: .analysisMetadata,
                payloadRoot: payloadRoot,
                entries: &entries
            )
        }

        for metadataDirectory in metadataDirectories {
            let directoryURL = sourceRoot.appendingPathComponent(
                metadataDirectory.name,
                isDirectory: true
            )
            guard FileManager.default.fileExists(atPath: directoryURL.path) else { continue }
            for fileURL in try regularFilesRecursively(in: directoryURL) {
                try Task.checkCancellation()
                guard let suffix = relativePath(of: fileURL, inside: directoryURL) else {
                    throw ArchiveError.invalidSource(fileURL.lastPathComponent)
                }
                try stageFile(
                    at: fileURL,
                    relativePath: "\(metadataDirectory.name)/\(suffix)",
                    kind: metadataDirectory.kind,
                    payloadRoot: payloadRoot,
                    entries: &entries
                )
            }
        }

        entries.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        let cleanedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let manifest = Manifest(
            schemaVersion: currentSchemaVersion,
            projectID: UUID(),
            title: cleanedTitle.isEmpty ? sourceRoot.lastPathComponent : cleanedTitle,
            exportedAt: Date(),
            exportedByAppVersion: appVersion,
            exportedByAppBuild: appBuild,
            files: entries
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let encodedManifest = try encoder.encode(manifest)
        try encodedManifest.write(
            to: stagingRoot.appendingPathComponent(manifestFileName),
            options: .atomic
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let persistedManifest = try decoder.decode(Manifest.self, from: encodedManifest)

        let cancellationObservedAfterCommit = try createZipAtomically(
            from: stagingRoot,
            at: destinationURL
        )
        return ImageAnalysisProjectArchiveExportCommit(
            requestID: request.requestID,
            manifest: persistedManifest,
            destinationURL: destinationURL.standardizedFileURL,
            cancellationObservedAfterCommit: cancellationObservedAfterCommit
        )
    }

    static func inspect(_ archiveURL: URL) async throws -> Preview {
        try await service.inspect(archiveURL)
    }

    static func performInspection(_ archiveURL: URL) throws -> Preview {
        try Task.checkCancellation()
        let extracted = try extractArchive(archiveURL)
        defer { try? FileManager.default.removeItem(at: extracted.stagingRoot) }
        let manifest = try readManifest(in: extracted.archiveRoot)
        try validatePayload(manifest: manifest, archiveRoot: extracted.archiveRoot)
        try Task.checkCancellation()
        return Preview(
            title: manifest.title,
            exportedAt: manifest.exportedAt,
            imageCount: manifest.files.count { $0.kind == .image },
            fileCount: manifest.files.count
        )
    }

    /// Validates the complete archive before creating or modifying the destination.
    @discardableResult
    static func importProject(
        from archiveURL: URL,
        to destinationURL: URL,
        installStaging: (@Sendable (URL, URL, Bool) throws -> Void)? = nil
    ) async throws -> Manifest {
        let commit = try await service.importProject(ImageAnalysisProjectArchiveImportRequest(
            requestID: UUID(),
            archiveURL: archiveURL,
            destinationURL: destinationURL,
            installStaging: installStaging
        ))
        return commit.manifest
    }

    static func performImport(
        _ request: ImageAnalysisProjectArchiveImportRequest
    ) throws -> ImageAnalysisProjectArchiveImportCommit {
        try Task.checkCancellation()
        let archiveURL = request.archiveURL
        let destinationURL = request.destinationURL
        let installStaging = request.installStaging
        let extracted = try extractArchive(archiveURL)
        defer { try? FileManager.default.removeItem(at: extracted.stagingRoot) }
        let manifest = try readManifest(in: extracted.archiveRoot)
        try validatePayload(manifest: manifest, archiveRoot: extracted.archiveRoot)

        let destination = destinationURL.standardizedFileURL
        let destinationExisted = FileManager.default.fileExists(atPath: destination.path)
        if destinationExisted {
            let contents = try FileManager.default.contentsOfDirectory(atPath: destination.path)
            guard contents.isEmpty else { throw ArchiveError.destinationNotEmpty }
        }

        let importStaging = destination.deletingLastPathComponent().appendingPathComponent(
            ".\(destination.lastPathComponent).\(UUID().uuidString).importing",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: importStaging) }
        try FileManager.default.createDirectory(at: importStaging, withIntermediateDirectories: true)
        let payloadRoot = extracted.archiveRoot
            .appendingPathComponent(payloadDirectoryName, isDirectory: true)
        for entry in manifest.files {
            try Task.checkCancellation()
            guard let source = safeURL(for: entry.path, inside: payloadRoot),
                  let target = safeURL(for: entry.path, inside: importStaging) else {
                throw ArchiveError.unsafePath(entry.path)
            }
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.copyItem(at: source, to: target)
        }
        try rebaseImportedAnalysisCases(
            in: importStaging,
            finalDestination: destination,
            manifest: manifest
        )
        try Task.checkCancellation()
        if let installStaging {
            try installStaging(importStaging, destination, destinationExisted)
        } else {
            try installImportedProject(
                from: importStaging,
                to: destination,
                replacingEmptyDestination: destinationExisted
            )
        }
        return ImageAnalysisProjectArchiveImportCommit(
            requestID: request.requestID,
            manifest: manifest,
            destinationURL: destination,
            replacedEmptyDestination: destinationExisted,
            cancellationObservedAfterCommit: Task.isCancelled
        )
    }

    /// Commits the fully validated import in one filesystem operation. In particular, an empty
    /// destination selected by `NSSavePanel` is replaced atomically instead of being removed in a
    /// separate crash window before the staged project is moved into place.
    private static func installImportedProject(
        from importStaging: URL,
        to destination: URL,
        replacingEmptyDestination: Bool
    ) throws {
        if replacingEmptyDestination {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: importStaging)
        } else {
            try FileManager.default.moveItem(at: importStaging, to: destination)
        }
    }

    private static func rebaseImportedAnalysisCases(
        in importedRoot: URL,
        finalDestination: URL,
        manifest: Manifest
    ) throws {
        let imagesByHash = Dictionary(
            grouping: manifest.files.filter { $0.kind == .image },
            by: { $0.sha256.lowercased() }
        )
        let caseEntries = manifest.files.filter {
            $0.kind == .analysisMetadata
                && $0.path.hasPrefix(".photo_analysis/cases/")
                && $0.path.hasSuffix(".analysis.json")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        for entry in caseEntries {
            try Task.checkCancellation()
            guard let caseURL = safeURL(for: entry.path, inside: importedRoot) else {
                throw ArchiveError.unsafePath(entry.path)
            }
            var analysisCase: AnalysisCase
            do {
                analysisCase = try decoder.decode(
                    AnalysisCase.self,
                    from: Data(contentsOf: caseURL)
                )
            } catch {
                throw ArchiveError.malformedManifest(
                    "An analysis case in this archive (\(entry.path)) is damaged or from a newer version of Photo Agent, so the archive can't be opened."
                )
            }
            let candidates = imagesByHash[analysisCase.source.sha256.lowercased()] ?? []
            let imagePath = candidates.first {
                URL(fileURLWithPath: $0.path).lastPathComponent
                    == analysisCase.source.filenameAtCreation
            }?.path ?? (candidates.count == 1 ? candidates[0].path : nil)
            guard let imagePath,
                  let importedImageURL = safeURL(for: imagePath, inside: finalDestination) else {
                throw ArchiveError.missingPayloadFile(analysisCase.source.filenameAtCreation)
            }
            analysisCase.relocateSource(to: importedImageURL)
            try analysisCase.validateForPersistence()
            try encoder.encode(analysisCase).write(to: caseURL, options: .atomic)
        }
    }

    private static func normalizedImageURLs(_ urls: [URL], inside root: URL) throws -> [URL] {
        var seen: Set<URL> = []
        var result: [URL] = []
        for url in urls {
            try Task.checkCancellation()
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL
            guard resolved.deletingLastPathComponent() == root else {
                throw ArchiveError.sourceOutsideWorkingFolder(url.lastPathComponent)
            }
            guard SupportedImageFormats.isSupported(url: resolved) else { continue }
            let values = try resolved.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw ArchiveError.invalidSource(url.lastPathComponent)
            }
            if seen.insert(resolved).inserted { result.append(resolved) }
        }
        return result.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private static func regularFilesRecursively(in directory: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsPackageDescendants]
        ) else { return [] }
        var files: [URL] = []
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            if values.isRegularFile == true { files.append(url) }
        }
        return files.sorted { $0.path < $1.path }
    }

    private static func relativePath(of fileURL: URL, inside directoryURL: URL) -> String? {
        let rootComponents = directoryURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let fileComponents = fileURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard fileComponents.count > rootComponents.count,
              fileComponents.prefix(rootComponents.count).elementsEqual(rootComponents) else {
            return nil
        }
        return fileComponents.dropFirst(rootComponents.count).joined(separator: "/")
    }

    private static func stageData(
        _ data: Data,
        relativePath: String,
        kind: FileKind,
        payloadRoot: URL,
        entries: inout [Manifest.File]
    ) throws {
        if entries.contains(where: { $0.path == relativePath }) { return }
        guard let target = safeURL(for: relativePath, inside: payloadRoot) else {
            throw ArchiveError.unsafePath(relativePath)
        }
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: target, options: .atomic)
        let digest = try hashFile(at: target).lowercaseHexString
        entries.append(Manifest.File(
            path: relativePath,
            kind: kind,
            byteCount: Int64(data.count),
            sha256: digest
        ))
    }

    private static func stageFile(
        at source: URL,
        relativePath: String,
        kind: FileKind,
        payloadRoot: URL,
        entries: inout [Manifest.File]
    ) throws {
        if entries.contains(where: { $0.path == relativePath }) { return }
        guard let target = safeURL(for: relativePath, inside: payloadRoot) else {
            throw ArchiveError.unsafePath(relativePath)
        }
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let fileSize = values.fileSize else {
            throw ArchiveError.invalidSource(source.lastPathComponent)
        }
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(at: source, to: target)
        let digest = try hashFile(at: target).lowercaseHexString
        entries.append(Manifest.File(
            path: relativePath,
            kind: kind,
            byteCount: Int64(fileSize),
            sha256: digest
        ))
    }

    private static func validatePayload(manifest: Manifest, archiveRoot: URL) throws {
        try Task.checkCancellation()
        let payloadRoot = archiveRoot.appendingPathComponent(payloadDirectoryName, isDirectory: true)
        let declaredPaths = Set(manifest.files.map(\.path))
        guard declaredPaths.count == manifest.files.count else {
            throw ArchiveError.malformedManifest("It contains duplicate file paths.")
        }

        for entry in manifest.files {
            try Task.checkCancellation()
            guard entry.byteCount >= 0,
                  entry.sha256.count == 64,
                  entry.sha256.allSatisfy({ $0.isHexDigit }),
                  let fileURL = safeURL(for: entry.path, inside: payloadRoot) else {
                throw ArchiveError.unsafePath(entry.path)
            }
            let values: URLResourceValues
            do {
                values = try fileURL.resourceValues(forKeys: [
                    .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
                ])
            } catch {
                throw ArchiveError.missingPayloadFile(entry.path)
            }
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw ArchiveError.missingPayloadFile(entry.path)
            }
            guard values.fileSize.map(Int64.init) == entry.byteCount else {
                throw ArchiveError.fileSizeMismatch(entry.path)
            }
            let digest = try hashFile(at: fileURL).lowercaseHexString
            guard digest == entry.sha256.lowercased() else {
                throw ArchiveError.checksumMismatch(entry.path)
            }
        }

        for fileURL in try regularFilesRecursively(in: payloadRoot) {
            let suffix = String(fileURL.path.dropFirst(payloadRoot.path.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard declaredPaths.contains(suffix) else {
                throw ArchiveError.unexpectedPayloadFile(suffix)
            }
        }
        try Task.checkCancellation()
    }

    private static func safeURL(for relativePath: String, inside root: URL) -> URL? {
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.contains("\\"),
              relativePath.split(separator: "/").allSatisfy({ $0 != ".." && $0 != "." }) else {
            return nil
        }
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let candidate = root.appendingPathComponent(relativePath).standardizedFileURL
        let resolvedPath = candidate.resolvingSymlinksInPath().path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard resolvedPath.hasPrefix(prefix) else { return nil }
        return candidate
    }

    private static func readManifest(in archiveRoot: URL) throws -> Manifest {
        let manifestURL = archiveRoot.appendingPathComponent(manifestFileName)
        guard FileManager.default.fileExists(atPath: manifestURL.path),
              (try? manifestURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
              SafePathComponent.isContained(manifestURL, in: archiveRoot) else {
            throw ArchiveError.manifestMissing
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let manifest = try decoder.decode(Manifest.self, from: Data(contentsOf: manifestURL))
            guard manifest.schemaVersion <= currentSchemaVersion else {
                throw ArchiveError.unsupportedSchemaVersion(manifest.schemaVersion)
            }
            return manifest
        } catch let error as ArchiveError {
            throw error
        } catch {
            throw ArchiveError.malformedManifest(error.localizedDescription)
        }
    }

    private static func hashFile(at url: URL, chunkSize: Int = 1 << 20) throws -> Data {
        precondition(chunkSize > 0)
        try Task.checkCancellation()

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return Data(hasher.finalize())
    }

    /// Builds into a sibling temporary file and checks cancellation before the single durable
    /// replace/move. Cancellation observed after that operation is returned as commit evidence.
    private static func createZipAtomically(from source: URL, at destination: URL) throws -> Bool {
        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let temporary = parent.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).partial")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try runDitto(["-c", "-k", "--keepParent", source.path, temporary.path])
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
        return Task.isCancelled
    }

    private static func extractArchive(_ source: URL) throws -> (stagingRoot: URL, archiveRoot: URL) {
        let stagingRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("pint-import-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
            do {
                try GuardedZipExtraction.extract(source, into: stagingRoot, limits: .analysisProject)
            } catch GuardedZipExtraction.ExtractionError.commandFailed(let status) {
                throw ArchiveError.archiveCommandFailed(status)
            }
            let archiveRoot = try resolveArchiveRoot(in: stagingRoot)
            return (stagingRoot, archiveRoot)
        } catch {
            try? FileManager.default.removeItem(at: stagingRoot)
            throw error
        }
    }

    private static func resolveArchiveRoot(in stagingRoot: URL) throws -> URL {
        if FileManager.default.fileExists(
            atPath: stagingRoot.appendingPathComponent(manifestFileName).path
        ) {
            return stagingRoot
        }
        let children = try FileManager.default.contentsOfDirectory(
            at: stagingRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        )
        if children.count == 1,
           let child = children.first,
           let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
           values.isDirectory == true,
           values.isSymbolicLink != true,
           FileManager.default.fileExists(
               atPath: child.appendingPathComponent(manifestFileName).path
           ) {
            return child
        }
        throw ArchiveError.manifestMissing
    }

    private static func runDitto(_ arguments: [String]) throws {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments
        try process.run()
        ActiveSubprocessRegistry.shared.register(process)
        defer { ActiveSubprocessRegistry.shared.unregister(process) }
        while process.isRunning {
            if Task.isCancelled {
                process.terminate()
                let deadline = Date().addingTimeInterval(2.0)
                while process.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
                process.waitUntilExit()
                throw CancellationError()
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        process.waitUntilExit()
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else {
            throw ArchiveError.archiveCommandFailed(process.terminationStatus)
        }
    }
}

nonisolated struct ImageAnalysisProjectArchiveExportRequest: Sendable {
    let requestID: UUID
    let sourceFolderURL: URL
    let imageURLs: [URL]
    let title: String
    let destinationURL: URL
    let appVersion: String
    let appBuild: String
    var analysisCases: [AnalysisCase] = []
    var folderMapDocument: AnalysisFolderMapDocument?
}

nonisolated struct ImageAnalysisProjectArchiveImportRequest: Sendable {
    let requestID: UUID
    let archiveURL: URL
    let destinationURL: URL
    let installStaging: (@Sendable (URL, URL, Bool) throws -> Void)?
}

/// Immutable evidence that the archive's sibling temporary file was durably installed. A task
/// cancelled during the non-preemptible final move still receives a committed result.
nonisolated struct ImageAnalysisProjectArchiveExportCommit: Equatable, Sendable {
    let requestID: UUID
    let manifest: ImageAnalysisProjectArchive.Manifest
    let destinationURL: URL
    let cancellationObservedAfterCommit: Bool
}

/// Immutable evidence that a fully validated import staging directory was installed. Cancellation
/// is checked immediately before the install; after that point the commit is reported truthfully.
nonisolated struct ImageAnalysisProjectArchiveImportCommit: Equatable, Sendable {
    let requestID: UUID
    let manifest: ImageAnalysisProjectArchive.Manifest
    let destinationURL: URL
    let replacedEmptyDestination: Bool
    let cancellationObservedAfterCommit: Bool
}

/// Injectable whole-operation boundary used to verify executor and serialization behavior without
/// depending on real volume speed. Production closures own every synchronous Foundation/Process call.
nonisolated struct ImageAnalysisProjectArchiveIO: Sendable {
    let export: @Sendable (
        ImageAnalysisProjectArchiveExportRequest
    ) throws -> ImageAnalysisProjectArchiveExportCommit
    let inspect: @Sendable (URL) throws -> ImageAnalysisProjectArchive.Preview
    let importProject: @Sendable (
        ImageAnalysisProjectArchiveImportRequest
    ) throws -> ImageAnalysisProjectArchiveImportCommit

    static let system = ImageAnalysisProjectArchiveIO(
        export: { try ImageAnalysisProjectArchive.performExport($0) },
        inspect: { try ImageAnalysisProjectArchive.performInspection($0) },
        importProject: { try ImageAnalysisProjectArchive.performImport($0) }
    )
}

/// Serializes complete project archive reads, enumerations, staging writes, subprocess waits, and
/// final commits away from MainActor. Methods intentionally contain no suspension point once their
/// synchronous operation begins, so a second archive workflow cannot interleave at a hash boundary.
actor ImageAnalysisProjectArchiveService {
    static let shared = ImageAnalysisProjectArchiveService()

    private let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    private let io: ImageAnalysisProjectArchiveIO

    init(
        filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.analysis-project-archive",
            qos: .utility
        ),
        io: ImageAnalysisProjectArchiveIO = .system
    ) {
        self.filesystemQueue = filesystemQueue
        self.io = io
    }

    func export(
        _ request: ImageAnalysisProjectArchiveExportRequest
    ) throws -> ImageAnalysisProjectArchiveExportCommit {
        try Task.checkCancellation()
        let commit = try io.export(request)
        guard Task.isCancelled, !commit.cancellationObservedAfterCommit else { return commit }
        return ImageAnalysisProjectArchiveExportCommit(
            requestID: commit.requestID,
            manifest: commit.manifest,
            destinationURL: commit.destinationURL,
            cancellationObservedAfterCommit: true
        )
    }

    func inspect(_ archiveURL: URL) throws -> ImageAnalysisProjectArchive.Preview {
        try Task.checkCancellation()
        let preview = try io.inspect(archiveURL)
        try Task.checkCancellation()
        return preview
    }

    func importProject(
        _ request: ImageAnalysisProjectArchiveImportRequest
    ) throws -> ImageAnalysisProjectArchiveImportCommit {
        try Task.checkCancellation()
        let commit = try io.importProject(request)
        guard Task.isCancelled, !commit.cancellationObservedAfterCommit else { return commit }
        return ImageAnalysisProjectArchiveImportCommit(
            requestID: commit.requestID,
            manifest: commit.manifest,
            destinationURL: commit.destinationURL,
            replacedEmptyDestination: commit.replacedEmptyDestination,
            cancellationObservedAfterCommit: true
        )
    }
}
