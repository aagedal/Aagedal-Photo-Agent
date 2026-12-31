import Foundation
import os
import Security

nonisolated private let logger = Logger(subsystem: "com.aagedal.photo-agent", category: "C2PASigning")

// MARK: - C2PA Action Model

nonisolated struct C2PAAction: Sendable {
    let action: String
    let softwareAgent: String?
    let description: String?
    let digitalSourceType: String?

    init(action: String, softwareAgent: String? = nil, description: String? = nil, digitalSourceType: String? = nil) {
        self.action = action
        self.softwareAgent = softwareAgent
        self.description = description
        self.digitalSourceType = digitalSourceType
    }
}

// MainActor extension for building actions from MainActor-isolated CameraRawSettings
extension C2PAAction {
    /// Build detailed C2PA actions describing what edits were applied.
    @MainActor
    static func fromSettings(_ settings: CameraRawSettings?, claimGenerator: String? = nil) -> [C2PAAction] {
        guard let settings, !settings.isEmpty else {
            return [C2PAAction(action: "c2pa.created")]
        }

        var actions: [C2PAAction] = [C2PAAction(action: "c2pa.opened", softwareAgent: claimGenerator)]

        // Color / tonal adjustments
        var colorParts: [String] = []
        if let v = settings.exposure2012, v != 0 { colorParts.append("Exposure \(v >= 0 ? "+" : "")\(String(format: "%.2f", v))") }
        if let v = settings.contrast2012, v != 0 { colorParts.append("Contrast \(v > 0 ? "+" : "")\(v)") }
        if let v = settings.highlights2012, v != 0 { colorParts.append("Highlights \(v > 0 ? "+" : "")\(v)") }
        if let v = settings.shadows2012, v != 0 { colorParts.append("Shadows \(v > 0 ? "+" : "")\(v)") }
        if let v = settings.whites2012, v != 0 { colorParts.append("Whites \(v > 0 ? "+" : "")\(v)") }
        if let v = settings.blacks2012, v != 0 { colorParts.append("Blacks \(v > 0 ? "+" : "")\(v)") }
        if let v = settings.saturation, v != 0 { colorParts.append("Saturation \(v > 0 ? "+" : "")\(v)") }
        if let v = settings.vibrance, v != 0 { colorParts.append("Vibrance \(v > 0 ? "+" : "")\(v)") }
        if let v = settings.globalDensity, v != 0 { colorParts.append("Density \(v > 0 ? "+" : "")\(v)") }
        if let v = settings.sharpness, v != 0 { colorParts.append("Sharpness +\(v)") }
        if let v = settings.clarity2012, v != 0 { colorParts.append("Clarity \(v > 0 ? "+" : "")\(v)") }
        if let v = settings.dehaze, v != 0 { colorParts.append("Dehaze \(v > 0 ? "+" : "")\(v)") }

        // White balance
        if let temp = settings.temperature ?? settings.incrementalTemperature,
           let tintVal = settings.tint ?? settings.incrementalTint {
            colorParts.append("White Balance \(temp)K/\(tintVal > 0 ? "+" : "")\(tintVal)")
        } else if let temp = settings.temperature ?? settings.incrementalTemperature {
            colorParts.append("White Balance \(temp)K")
        }

        // Tone curve
        if let curve = settings.toneCurve, !curve.isEmpty {
            colorParts.append("Tone curve adjusted")
        }

        // HDR tone mapping
        if settings.hdrEditMode == 1 {
            colorParts.append("HDR tone mapping")
        }

        if !colorParts.isEmpty {
            actions.append(C2PAAction(
                action: "c2pa.color_adjustments",
                softwareAgent: claimGenerator,
                description: colorParts.joined(separator: ", ")
            ))
        }

        // Crop
        if let crop = settings.crop, !(crop.isEmpty) {
            var cropDesc = "Image cropped"
            if let angle = crop.angle, abs(angle) > 0.01 {
                cropDesc += String(format: ", rotated %.1f°", angle)
            }
            actions.append(C2PAAction(
                action: "c2pa.cropped",
                softwareAgent: claimGenerator,
                description: cropDesc
            ))
        }

        // Local mask adjustments
        if let masks = settings.localAdjustments, !masks.isEmpty {
            let activeMasks = masks.filter { $0.enabled && $0.hasAdjustments }
            if !activeMasks.isEmpty {
                actions.append(C2PAAction(
                    action: "c2pa.edited",
                    softwareAgent: claimGenerator,
                    description: "\(activeMasks.count) local mask adjustment\(activeMasks.count == 1 ? "" : "s")"
                ))
            }
        }

        // Anonymizer redaction (face blur / Black Out). Recorded as an edit with a description:
        // `c2pa.redacted` is reserved for removing assertions from an ingredient manifest.
        if settings.hasActiveRedaction {
            actions.append(C2PAAction(
                action: "c2pa.edited",
                softwareAgent: claimGenerator,
                description: C2PAAction.redactionDescription
            ))
        }

        // General edited action
        actions.append(C2PAAction(action: "c2pa.edited", softwareAgent: claimGenerator))

        return actions
    }
}

extension C2PAAction {
    nonisolated static let redactionDescription =
        "Regions redacted (Anonymizer blur/black-out); the unredacted source credential is not embedded"
}

/// How a rendered photo is signed. A camera-signed source is normally linked as the parent
/// ingredient (preserving its provenance chain), but that embeds the source's manifest and claim
/// thumbnail — the unredacted original. When the render redacts anything, the parent is omitted.
nonisolated enum C2PARenderSigningMode: Equatable, Sendable {
    /// No prior credential: plain first-time signing.
    case sign
    /// Camera-signed source and no redaction: link the source credential as parent ingredient.
    case signWithParentIngredient
    /// Camera-signed source whose render redacts pixels: plain signing, parent never embedded.
    case signOmittingRedactedParent

    static func forRender(sourceHasC2PA: Bool, renderedSettings: CameraRawSettings?) -> Self {
        guard sourceHasC2PA else { return .sign }
        return renderedSettings?.hasActiveRedaction == true ? .signOmittingRedactedParent : .signWithParentIngredient
    }
}

enum C2PASigningError: Error, LocalizedError {
    case c2patoolMissing
    case certificateNotConfigured
    case privateKeyNotConfigured
    case processFailed(String)
    case outputMissing
    case manifestSerializationFailed
    /// Installing the signed file failed and the original couldn't be put back; it is kept at
    /// the backup path (a hidden file next to the photo).
    case originalKeptAtBackup(fileName: String, backupName: String)

    var errorDescription: String? {
        switch self {
        case .c2patoolMissing:
            return String(localized: "Content Credentials aren't available in this copy of the app. Reinstall Photo Agent.")
        case .certificateNotConfigured:
            return String(localized: "No signing certificate configured. Import one in Settings → Signing.")
        case .privateKeyNotConfigured:
            return String(localized: "No private key found in Keychain for C2PA signing.")
        case .processFailed(let message):
            return String(localized: "Signing failed. \(message)")
        case .outputMissing:
            return String(localized: "c2patool produced no output file")
        case .manifestSerializationFailed:
            return String(localized: "Failed to serialize C2PA manifest JSON")
        case .originalKeptAtBackup(let fileName, let backupName):
            return String(localized: "Signing \(fileName) failed and the original couldn't be put back. It is kept as the hidden file \(backupName) in the same folder; rename it to \(fileName) to restore it.")
        }
    }
}

enum C2PAValidationError: Error, LocalizedError {
    case malformedOutput
    /// The tool ran but couldn't produce a report; `detail` is its own explanation.
    case reportFailed(String)

    var errorDescription: String? {
        switch self {
        case .malformedOutput:
            return String(localized: "The Content Credentials report couldn't be read.")
        case .reportFailed(let detail):
            return String(localized: "The Content Credentials couldn't be checked. \(detail)")
        }
    }
}

/// Small, file-version-aware cache. Validation is deliberately opt-in from the
/// inspector; no metadata or thumbnail path reads this cache.
private actor C2PAValidationCache {
    struct FileVersion: Equatable {
        let modificationDate: Date?
        let size: UInt64
        /// A changed trust list can turn an otherwise identical asset from
        /// "trust not checked" or "untrusted" into trusted, so it is part of
        /// the cache identity as well as the asset's own file version.
        let trustListModificationDates: [Date?]
    }

    private static let maxEntries = 256
    private var values: [URL: (FileVersion, C2PAValidationResult)] = [:]
    private var order: [URL] = []

    func value(for url: URL, version: FileVersion) -> C2PAValidationResult? {
        guard let cached = values[url], cached.0 == version else { return nil }
        return cached.1
    }

    func store(_ result: C2PAValidationResult, for url: URL, version: FileVersion) {
        values[url] = (version, result)
        order.removeAll { $0 == url }
        order.append(url)
        while order.count > Self.maxEntries {
            let evicted = order.removeFirst()
            values.removeValue(forKey: evicted)
        }
    }

    func removeValue(for url: URL) {
        values.removeValue(forKey: url)
        order.removeAll { $0 == url }
    }
}

nonisolated enum C2PASigningService {

    private static let validationCache = C2PAValidationCache()

    // MARK: - Discovery

    static var c2patoolPath: String? {
        Bundle.main.path(forResource: "c2patool", ofType: nil)
    }

    static var isAvailable: Bool {
        c2patoolPath != nil
    }

    // MARK: - Validation

    /// Validates the C2PA store using the bundled `c2patool` and local C2PA trust
    /// lists. The current official list is primary; the frozen interim list is a
    /// compatibility fallback for credentials created before the official program.
    @concurrent
    nonisolated static func validate(imageURL: URL) async throws -> C2PAValidationResult {
        try await validate(imageURL: imageURL, forceRefresh: false)
    }

    @concurrent
    nonisolated static func validate(imageURL: URL, forceRefresh: Bool) async throws -> C2PAValidationResult {
        guard let toolPath = c2patoolPath else {
            throw C2PASigningError.c2patoolMissing
        }

        let normalizedURL = imageURL.standardizedFileURL
        let trustConfigurations = await C2PATrustListService.shared.cachedTrustConfigurations()
        let attributes = try FileManager.default.attributesOfItem(atPath: normalizedURL.path(percentEncoded: false))
        let trustListModificationDates = trustConfigurations.flatMap(\.fileURLs).map {
            try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
        let version = C2PAValidationCache.FileVersion(
            modificationDate: attributes[.modificationDate] as? Date,
            size: (attributes[.size] as? NSNumber)?.uint64Value ?? 0,
            trustListModificationDates: trustListModificationDates
        )
        if !forceRefresh, let cached = await validationCache.value(for: normalizedURL, version: version) {
            return cached
        }

        var result: C2PAValidationResult
        if let primaryConfiguration = trustConfigurations.first {
            result = try await validationResult(
                toolPath: toolPath,
                imageURL: normalizedURL,
                trustConfiguration: primaryConfiguration
            )
            if result.status == .trusted {
                result = withTrustSource(result, primaryConfiguration.source)
            }
            // Existing credentials often predate the official program. Check the
            // frozen interim list only when the official list did not recognize an
            // otherwise valid signature, never to override an invalid result.
            if result.status == .untrusted {
                for compatibilityConfiguration in trustConfigurations.dropFirst() {
                    let compatibilityResult = try await validationResult(
                        toolPath: toolPath,
                        imageURL: normalizedURL,
                        trustConfiguration: compatibilityConfiguration
                    )
                    if compatibilityResult.status == .trusted {
                        result = C2PAValidationResult(
                            status: .trusted,
                            signer: compatibilityResult.signer,
                            issuer: compatibilityResult.issuer,
                            message: String(localized: "The signature is valid and trusted by the legacy C2PA compatibility list."),
                            rawValidationCodes: compatibilityResult.rawValidationCodes,
                            trustSource: compatibilityConfiguration.source
                        )
                        break
                    }
                }
            }
        } else {
            result = try await validationResult(toolPath: toolPath, imageURL: normalizedURL, trustConfiguration: nil)
        }
        if trustConfigurations.isEmpty, result.status == .untrusted {
            result = C2PAValidationResult(
                status: .trustNotConfigured,
                signer: result.signer,
                issuer: result.issuer,
                message: String(localized: "The signature is valid, but no C2PA trust list is available to check its signer."),
                rawValidationCodes: result.rawValidationCodes
            )
        }
        await validationCache.store(result, for: normalizedURL, version: version)
        return result
    }

    private static func validationResult(
        toolPath: String,
        imageURL: URL,
        trustConfiguration: C2PATrustConfiguration?
    ) async throws -> C2PAValidationResult {
        var arguments = [imageURL.path(percentEncoded: false)]
        if let trustConfiguration {
            arguments.append("trust")
            arguments.append(contentsOf: trustConfiguration.arguments)
        }
        // Process.run is cancellation-aware and terminates c2patool when the detail
        // sheet closes. Validation failures may use a non-zero status while still
        // supplying a useful JSON report on stdout.
        let output = try await Process.run(
            executableURL: URL(fileURLWithPath: toolPath),
            arguments: arguments,
            allowNonZeroExit: true
        )
        try Task.checkCancellation()
        guard !output.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let detail = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw C2PAValidationError.reportFailed(detail.isEmpty ? String(localized: "No report was produced.") : detail)
        }
        do {
            return try parseValidationInfoJSON(Data(output.stdout.utf8))
        } catch {
            let detail = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if !detail.isEmpty {
                throw C2PAValidationError.reportFailed(detail)
            }
            throw error
        }
    }

    static func invalidateValidationCache(for imageURL: URL) async {
        await validationCache.removeValue(for: imageURL.standardizedFileURL)
    }

    private static func withTrustSource(_ result: C2PAValidationResult, _ source: C2PATrustSource) -> C2PAValidationResult {
        C2PAValidationResult(
            status: result.status,
            signer: result.signer,
            issuer: result.issuer,
            message: result.message,
            rawValidationCodes: result.rawValidationCodes,
            trustSource: source
        )
    }

    /// Parses the default `c2patool <image>` JSON report. Kept independent of SwiftExif's
    /// manifest decoding so c2patool format changes cannot affect metadata display.
    static func parseValidationInfoJSON(_ data: Data) throws -> C2PAValidationResult {
        guard let jsonObject = try? JSONSerialization.jsonObject(with: data),
              let root = jsonObject as? [String: Any] else {
            throw C2PAValidationError.malformedOutput
        }

        let state = (root["validation_state"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let entries = validationEntries(in: root["validation_status"])
        let codes = entries.compactMap(\.code)
        // `signingCredential.untrusted` is a trust warning, not proof that the
        // signature is broken. c2patool versions may report that warning as false.
        let hasFailures = entries.contains {
            $0.success == false && !($0.code?.lowercased().contains("signingcredential.untrusted") ?? false)
        }
            || state == "invalid"
            || state == "failed"
            || state == "failure"
        let isTrusted = codes.contains { $0.caseInsensitiveCompare("signingCredential.trusted") == .orderedSame }
        let isUntrusted = codes.contains { $0.caseInsensitiveCompare("signingCredential.untrusted") == .orderedSame }
        let signer = stringValue(in: root, keys: ["signer", "signer_name", "signerName", "subject"])
        let issuer = stringValue(in: root, keys: ["issuer", "issuer_name", "issuerName"])
        let explanation = entries.compactMap(\.explanation).first

        if state == nil && entries.isEmpty {
            throw C2PAValidationError.malformedOutput
        }
        if state == "not present" || state == "no manifest" {
            return C2PAValidationResult(status: .notPresent, signer: signer, issuer: issuer, message: String(localized: "No Content Credentials were found."), rawValidationCodes: codes)
        }
        if hasFailures {
            return C2PAValidationResult(status: .invalid, signer: signer, issuer: issuer, message: explanation ?? String(localized: "The Content Credentials signature did not validate."), rawValidationCodes: codes)
        }
        // An explicit untrusted credential always wins over a generic state string.
        // Never use substring matching here: "untrusted" itself contains "trusted".
        if isUntrusted || state == "untrusted" || state == "not trusted" || state == "not_trusted" {
            let message = explanation.map {
                String(localized: "The signature is valid, but signer trust could not be established. \($0)")
            } ?? String(localized: "The signature is valid, but signer trust could not be established.")
            return C2PAValidationResult(status: .untrusted, signer: signer, issuer: issuer, message: message, rawValidationCodes: codes)
        }
        if state == "trusted" || isTrusted {
            return C2PAValidationResult(status: .trusted, signer: signer, issuer: issuer, message: explanation ?? String(localized: "The signature is valid and the signer is trusted."), rawValidationCodes: codes)
        }
        if state == "valid" {
            return C2PAValidationResult(status: .untrusted, signer: signer, issuer: issuer, message: explanation ?? String(localized: "The signature is valid, but signer trust could not be established."), rawValidationCodes: codes)
        }
        return C2PAValidationResult(status: .unsupported, signer: signer, issuer: issuer, message: explanation ?? String(localized: "This c2patool validation format is not supported."), rawValidationCodes: codes)
    }

    private struct ValidationEntry {
        let code: String?
        let success: Bool?
        let explanation: String?
    }

    private static func validationEntries(in value: Any?) -> [ValidationEntry] {
        guard let values = value as? [[String: Any]] else { return [] }
        return values.map { value in
            ValidationEntry(
                code: value["code"] as? String,
                success: value["success"] as? Bool ?? value["passed"] as? Bool,
                explanation: value["explanation"] as? String ?? value["message"] as? String
            )
        }
    }

    private static func stringValue(in root: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = root[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    // MARK: - Signing

    /// Sign an image with a C2PA manifest (first-time signing, no prior C2PA).
    @concurrent
    nonisolated static func sign(
        imageURL: URL,
        certificatePath: String,
        privateKeyPEM: String,
        author: String?,
        actions: [C2PAAction] = [C2PAAction(action: "c2pa.created")],
        digitalSourceType: String? = nil
    ) async throws {
        guard let toolPath = c2patoolPath else {
            throw C2PASigningError.c2patoolMissing
        }

        try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) {
            let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"

            let stagingDir = makeStagingDirectory(beside: imageURL)
            let manifestFile = stagingDir.appendingPathComponent("manifest.json")
            let outputFile = stagingDir.appendingPathComponent("output_\(imageURL.lastPathComponent)")

            defer {
                try? FileManager.default.removeItem(at: stagingDir)
            }

            // Build manifest JSON; the private key is passed via the environment, not on disk.
            let claimGenerator = "Aagedal Photo Agent/\(appVersion)"
            let effectiveActions = actions.map { a in
                C2PAAction(
                    action: a.action,
                    softwareAgent: a.softwareAgent ?? claimGenerator,
                    description: a.description,
                    digitalSourceType: a.digitalSourceType ?? digitalSourceType
                )
            }
            let manifestData = try buildManifestJSON(
                title: imageURL.lastPathComponent,
                author: author,
                actions: effectiveActions,
                certificatePath: certificatePath,
                claimGenerator: claimGenerator
            )
            try manifestData.write(to: manifestFile)

            let imagePath = imageURL.path(percentEncoded: false)

            // c2patool <input> -m <manifest.json> -o <output> -f
            let arguments = signArguments(
                imagePath: imagePath,
                manifestPath: manifestFile.path(percentEncoded: false),
                outputPath: outputFile.path(percentEncoded: false)
            )

            logger.info("Signing: \(imageURL.lastPathComponent, privacy: .private(mask: .hash))")

            do {
                _ = try await Process.run(
                    executableURL: URL(fileURLWithPath: toolPath),
                    arguments: arguments,
                    environment: signingEnvironment(privateKeyPEM)
                )
            } catch {
                let message = error.localizedDescription
                logger.error("c2patool failed: \(message, privacy: .private)")
                throw C2PASigningError.processFailed(message)
            }

            guard FileManager.default.fileExists(atPath: outputFile.path(percentEncoded: false)) else {
                throw C2PASigningError.outputMissing
            }

            // Replace original with signed output (same-volume rename when stagingDir succeeded)
            try replaceWithSignedOutput(outputFile, at: imageURL)
            await invalidateValidationCache(for: imageURL)

            logger.info("Signed successfully: \(imageURL.lastPathComponent, privacy: .private(mask: .hash))")
        }
    }

    /// Sign an image that already has C2PA, preserving the history chain.
    ///
    /// Uses c2patool's `--ingredient` extraction + `--parent` flag to read the existing
    /// manifest store and embed it as a parent ingredient in the new signature.
    @concurrent
    nonisolated static func signPreservingHistory(
        imageURL: URL,
        certificatePath: String,
        privateKeyPEM: String,
        author: String?,
        actions: [C2PAAction] = [C2PAAction(action: "c2pa.opened"), C2PAAction(action: "c2pa.edited")],
        digitalSourceType: String? = nil
    ) async throws {
        guard let toolPath = c2patoolPath else {
            throw C2PASigningError.c2patoolMissing
        }

        try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) {
            let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"

            let stagingDir = makeStagingDirectory(beside: imageURL)
            let ingredientDir = stagingDir.appendingPathComponent("ingredient")
            let manifestFile = stagingDir.appendingPathComponent("manifest.json")
            let outputFile = stagingDir.appendingPathComponent("output_\(imageURL.lastPathComponent)")

            defer {
                try? FileManager.default.removeItem(at: stagingDir)
            }

            let imagePath = imageURL.path(percentEncoded: false)

            // Step 1: Extract ingredient data from the existing signed image
            // c2patool <input> --ingredient -o <ingredient_dir>
            do {
                _ = try await Process.run(
                    executableURL: URL(fileURLWithPath: toolPath),
                    arguments: [imagePath, "--ingredient", "-o", ingredientDir.path(percentEncoded: false)]
                )
            } catch {
                let message = error.localizedDescription
                logger.error("c2patool ingredient extraction failed: \(message, privacy: .private)")
                throw C2PASigningError.processFailed(String(localized: "Ingredient extraction failed: \(message)"))
            }

            // Step 2: Build manifest (the private key is passed via the environment, not on disk)
            let claimGenerator = "Aagedal Photo Agent/\(appVersion)"
            let effectiveActions = actions.map { a in
                C2PAAction(
                    action: a.action,
                    softwareAgent: a.softwareAgent ?? claimGenerator,
                    description: a.description,
                    digitalSourceType: a.digitalSourceType ?? digitalSourceType
                )
            }
            let manifestData = try buildManifestJSON(
                title: imageURL.lastPathComponent,
                author: author,
                actions: effectiveActions,
                certificatePath: certificatePath,
                claimGenerator: claimGenerator
            )
            try manifestData.write(to: manifestFile)

            // Step 3: Sign with parent ingredient
            // c2patool <input> -m <manifest.json> -p <ingredient_dir> -o <output> -f
            let signArguments = Self.signArguments(
                imagePath: imagePath,
                manifestPath: manifestFile.path(percentEncoded: false),
                outputPath: outputFile.path(percentEncoded: false),
                parentIngredientDirectoryPath: ingredientDir.path(percentEncoded: false)
            )

            logger.info("Re-signing with history: \(imageURL.lastPathComponent, privacy: .private(mask: .hash))")

            do {
                _ = try await Process.run(
                    executableURL: URL(fileURLWithPath: toolPath),
                    arguments: signArguments,
                    environment: signingEnvironment(privateKeyPEM)
                )
            } catch {
                let message = error.localizedDescription
                logger.error("c2patool signing failed: \(message, privacy: .private)")
                throw C2PASigningError.processFailed(message)
            }

            guard FileManager.default.fileExists(atPath: outputFile.path(percentEncoded: false)) else {
                throw C2PASigningError.outputMissing
            }

            // Replace original with signed output
            try replaceWithSignedOutput(outputFile, at: imageURL)
            await invalidateValidationCache(for: imageURL)

            logger.info("Re-signed successfully: \(imageURL.lastPathComponent, privacy: .private(mask: .hash))")
        }
    }

    // MARK: - Sign Rendered Image with Parent Ingredient

    /// Sign a rendered image, preserving C2PA history from the original source.
    ///
    /// The rendered output is a new file without C2PA. The parent source may have
    /// existing C2PA data that should be preserved as a parent ingredient.
    @concurrent
    nonisolated static func signWithParentIngredient(
        imageURL: URL,
        parentURL: URL,
        certificatePath: String,
        privateKeyPEM: String,
        author: String?,
        actions: [C2PAAction]
    ) async throws {
        guard let toolPath = c2patoolPath else {
            throw C2PASigningError.c2patoolMissing
        }

        try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) {
            let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"

            let stagingDir = makeStagingDirectory(beside: imageURL)
            let ingredientDir = stagingDir.appendingPathComponent("ingredient")
            let manifestFile = stagingDir.appendingPathComponent("manifest.json")
            let outputFile = stagingDir.appendingPathComponent("output_\(imageURL.lastPathComponent)")

            defer {
                try? FileManager.default.removeItem(at: stagingDir)
            }

            // Step 1: Extract ingredient data from the parent (original signed) image
            do {
                _ = try await Process.run(
                    executableURL: URL(fileURLWithPath: toolPath),
                    arguments: ingredientExtractionArguments(
                        parentPath: parentURL.path(percentEncoded: false),
                        ingredientDirectoryPath: ingredientDir.path(percentEncoded: false)
                    )
                )
            } catch {
                let message = error.localizedDescription
                logger.error("c2patool ingredient extraction failed: \(message, privacy: .private)")
                throw C2PASigningError.processFailed(String(localized: "Ingredient extraction failed: \(message)"))
            }

            // Step 2: Build manifest (the private key is passed via the environment, not on disk)
            let claimGenerator = "Aagedal Photo Agent/\(appVersion)"
            let effectiveActions = actions.map { a in
                C2PAAction(
                    action: a.action,
                    softwareAgent: a.softwareAgent ?? claimGenerator,
                    description: a.description,
                    digitalSourceType: a.digitalSourceType
                )
            }
            let manifestData = try buildManifestJSON(
                title: imageURL.lastPathComponent,
                author: author,
                actions: effectiveActions,
                certificatePath: certificatePath,
                claimGenerator: claimGenerator
            )
            try manifestData.write(to: manifestFile)

            // Step 3: Sign rendered output with parent ingredient
            let imagePath = imageURL.path(percentEncoded: false)
            let signArguments = Self.signArguments(
                imagePath: imagePath,
                manifestPath: manifestFile.path(percentEncoded: false),
                outputPath: outputFile.path(percentEncoded: false),
                parentIngredientDirectoryPath: ingredientDir.path(percentEncoded: false)
            )

            logger.info("Signing rendered image with parent ingredient: \(imageURL.lastPathComponent, privacy: .private(mask: .hash))")

            do {
                _ = try await Process.run(
                    executableURL: URL(fileURLWithPath: toolPath),
                    arguments: signArguments,
                    environment: signingEnvironment(privateKeyPEM)
                )
            } catch {
                let message = error.localizedDescription
                logger.error("c2patool signing failed: \(message, privacy: .private)")
                throw C2PASigningError.processFailed(message)
            }

            guard FileManager.default.fileExists(atPath: outputFile.path(percentEncoded: false)) else {
                throw C2PASigningError.outputMissing
            }

            // Replace rendered output with signed version
            try replaceWithSignedOutput(outputFile, at: imageURL)
            await invalidateValidationCache(for: imageURL)

            logger.info("Signed with parent ingredient: \(imageURL.lastPathComponent, privacy: .private(mask: .hash))")
        }
    }

    /// Creates a private staging directory next to `imageURL` so signed output lands on the
    /// same volume and replaces the target via an atomic same-filesystem rename. Falls back to
    /// the system temporary directory if the parent directory rejects creating a hidden directory.
    nonisolated private static func makeStagingDirectory(beside imageURL: URL) -> URL {
        let fm = FileManager.default
        let localDir = imageURL.deletingLastPathComponent()
            .appendingPathComponent(".c2pa_staging_\(UUID().uuidString)", isDirectory: true)
        if (try? fm.createDirectory(at: localDir, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])) != nil {
            return localDir
        }
        let fallbackDir = fm.temporaryDirectory
            .appendingPathComponent("c2pa_staging_\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: fallbackDir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        return fallbackDir
    }

    /// Swaps the signed output into place. The original is moved aside first and only deleted
    /// once the signed file is installed; if installing fails and the original can't be moved
    /// back, the backup is kept and the error names it.
    static func replaceWithSignedOutput(_ outputFile: URL, at imageURL: URL,
                                        fileManager: FileManager = .default) throws {
        let imagePath = imageURL.path(percentEncoded: false)
        let parentDir = imageURL.deletingLastPathComponent()
        let defaultBackupURL = parentDir
            .appendingPathComponent(".\(imageURL.lastPathComponent).c2pa_backup")
        // Avoid colliding with a stale backup left behind by an earlier failed sign.
        let backupURL = fileManager.fileExists(atPath: defaultBackupURL.path(percentEncoded: false))
            ? parentDir.appendingPathComponent(".\(imageURL.lastPathComponent).c2pa_backup.\(UUID().uuidString)")
            : defaultBackupURL
        let creationDate = (try? fileManager.attributesOfItem(atPath: imagePath))?[.creationDate] as? Date

        try fileManager.moveItem(at: imageURL, to: backupURL)
        do {
            try fileManager.moveItem(at: outputFile, to: imageURL)
        } catch {
            // A move across volumes copies; a failed copy can leave a partial file in the way.
            if fileManager.fileExists(atPath: imagePath) { try? fileManager.removeItem(at: imageURL) }
            do {
                try fileManager.moveItem(at: backupURL, to: imageURL)
            } catch {
                throw C2PASigningError.originalKeptAtBackup(
                    fileName: imageURL.lastPathComponent, backupName: backupURL.lastPathComponent)
            }
            throw error
        }
        try? fileManager.removeItem(at: backupURL)

        if let creationDate {
            try? fileManager.setAttributes([.creationDate: creationDate], ofItemAtPath: imagePath)
        }
    }

    // MARK: - c2patool arguments

    /// `c2patool <input> -m <manifest> [-p <parent ingredient dir>] -o <output> -f`. Only the
    /// parent-ingredient path passes `-p`; plain signing never references another file.
    nonisolated static func signArguments(
        imagePath: String,
        manifestPath: String,
        outputPath: String,
        parentIngredientDirectoryPath: String? = nil
    ) -> [String] {
        var arguments = [imagePath, "-m", manifestPath]
        if let parentIngredientDirectoryPath {
            arguments += ["-p", parentIngredientDirectoryPath]
        }
        arguments += ["-o", outputPath, "-f"]
        return arguments
    }

    /// `c2patool <parent> --ingredient -o <dir>`: extracts the parent's manifest store and
    /// thumbnail so a new signature can embed them.
    nonisolated static func ingredientExtractionArguments(
        parentPath: String,
        ingredientDirectoryPath: String
    ) -> [String] {
        [parentPath, "--ingredient", "-o", ingredientDirectoryPath]
    }

    // MARK: - Manifest Builder

    /// Infers the C2PA COSE algorithm identifier (`es256`, `es384`, `es512`, `ps256`, `ps384`,
    /// `ps512`) from the leaf certificate in a PEM file. Falls back to `es256` for test credentials
    /// or unreadable certificates.
    nonisolated static func signingAlgorithm(certificatePath: String) -> String {
        guard !certificatePath.isEmpty,
              let pem = try? String(contentsOfFile: certificatePath, encoding: .utf8),
              let derData = firstPEMCertificateDER(in: pem),
              let certificate = SecCertificateCreateWithData(nil, derData as CFData),
              let publicKey = SecCertificateCopyKey(certificate),
              let attributes = SecKeyCopyAttributes(publicKey) as? [CFString: Any],
              let keyType = attributes[kSecAttrKeyType] as? String,
              let keySize = attributes[kSecAttrKeySizeInBits] as? Int
        else {
            return "es256"
        }

        if keyType == (kSecAttrKeyTypeECSECPrimeRandom as String) {
            if keySize >= 512 { return "es512" }
            if keySize >= 384 { return "es384" }
            return "es256"
        }
        if keyType == (kSecAttrKeyTypeRSA as String) {
            if keySize >= 4096 { return "ps512" }
            if keySize >= 3072 { return "ps384" }
            return "ps256"
        }
        return "es256"
    }

    nonisolated private static func firstPEMCertificateDER(in pem: String) -> Data? {
        let beginMarker = "-----BEGIN CERTIFICATE-----"
        let endMarker = "-----END CERTIFICATE-----"
        guard let startRange = pem.range(of: beginMarker),
              let endRange = pem.range(of: endMarker, range: startRange.upperBound..<pem.endIndex) else {
            return nil
        }
        let body = pem[startRange.upperBound..<endRange.lowerBound]
            .filter { !$0.isWhitespace }
        return Data(base64Encoded: body)
    }

    /// Build c2patool manifest definition JSON.
    ///
    /// Empty credentials select c2patool's built-in test credential. It is useful for
    /// exercising the workflow but is not trusted by C2PA validators.
    static func buildManifestJSON(
        title: String?,
        author: String?,
        actions: [C2PAAction],
        certificatePath: String,
        claimGenerator: String,
        algorithm: String? = nil
    ) throws -> Data {
        let version = claimGenerator.components(separatedBy: "/").last ?? "0.0.0"
        let resolvedAlgorithm = algorithm ?? signingAlgorithm(certificatePath: certificatePath)

        var manifest: [String: Any] = [
            "alg": resolvedAlgorithm,
            "claim_generator": claimGenerator,
            "claim_generator_info": [
                ["name": "Aagedal Photo Agent", "version": version]
            ],
        ]
        if !certificatePath.isEmpty {
            manifest["sign_cert"] = certificatePath
        }

        if let title {
            manifest["title"] = title
        }

        // Build assertions
        var assertions: [[String: Any]] = []

        // Author assertion (CreativeWork with schema.org context)
        if let author, !author.isEmpty {
            assertions.append([
                "label": "stds.schema-org.CreativeWork",
                "data": [
                    "@context": "https://schema.org",
                    "@type": "CreativeWork",
                    "author": [["@type": "Person", "name": author]],
                ],
            ])
        }

        // Actions assertion with structured entries
        let actionEntries: [[String: Any]] = actions.map { action in
            var entry: [String: Any] = ["action": action.action]
            if let softwareAgent = action.softwareAgent {
                entry["softwareAgent"] = softwareAgent
            }
            if let description = action.description {
                entry["parameters"] = ["description": description]
            }
            if let digitalSourceType = action.digitalSourceType {
                entry["digitalSourceType"] = digitalSourceType
            }
            return entry
        }
        if !actionEntries.isEmpty {
            assertions.append([
                "label": "c2pa.actions",
                "data": ["actions": actionEntries],
            ])
        }

        manifest["assertions"] = assertions

        guard JSONSerialization.isValidJSONObject(manifest) else {
            throw C2PASigningError.manifestSerializationFailed
        }

        return try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
    }

    private static func signingEnvironment(_ privateKeyPEM: String) -> [String: String]? {
        privateKeyPEM.isEmpty ? nil : ["C2PA_PRIVATE_KEY": privateKeyPEM]
    }
}

/// Immutable credentials captured before an FTP upload. Rendered derivatives are
/// created after the upload sheet closes, so the view model carries this value into
/// the render pipeline and signs the actual files that will be transferred.
nonisolated struct C2PAUploadSigningConfiguration: Sendable {
    let certificatePath: String
    let privateKeyPEM: String
    let author: String?
    let usesTestCertificate: Bool

    func sign(_ imageURL: URL) async throws {
        try await C2PASigningService.sign(
            imageURL: imageURL,
            certificatePath: usesTestCertificate ? "" : certificatePath,
            privateKeyPEM: privateKeyPEM,
            author: author?.isEmpty == true ? nil : author
        )
    }

    /// Signs a prepared upload file while preserving camera provenance chains and recording
    /// Develop/Anonymizer edit actions. Redacted renders omit the unredacted parent ingredient.
    @concurrent
    nonisolated func sign(
        _ imageURL: URL,
        sourceURL: URL,
        isRendered: Bool,
        actions: [C2PAAction],
        hasActiveRedaction: Bool
    ) async throws {
        let effectiveCertificatePath = usesTestCertificate ? "" : certificatePath
        let effectiveAuthor = author?.isEmpty == true ? nil : author
        let sourceHasC2PA = SwiftExifReadService.fileHasContentCredentials(at: sourceURL)

        if isRendered {
            if sourceHasC2PA && !hasActiveRedaction {
                try await C2PASigningService.signWithParentIngredient(
                    imageURL: imageURL,
                    parentURL: sourceURL,
                    certificatePath: effectiveCertificatePath,
                    privateKeyPEM: privateKeyPEM,
                    author: effectiveAuthor,
                    actions: actions
                )
            } else {
                try await C2PASigningService.sign(
                    imageURL: imageURL,
                    certificatePath: effectiveCertificatePath,
                    privateKeyPEM: privateKeyPEM,
                    author: effectiveAuthor,
                    actions: actions
                )
            }
        } else if sourceHasC2PA {
            try await C2PASigningService.signPreservingHistory(
                imageURL: imageURL,
                certificatePath: effectiveCertificatePath,
                privateKeyPEM: privateKeyPEM,
                author: effectiveAuthor
            )
        } else {
            try await C2PASigningService.sign(
                imageURL: imageURL,
                certificatePath: effectiveCertificatePath,
                privateKeyPEM: privateKeyPEM,
                author: effectiveAuthor
            )
        }
    }
}

/// Immutable credentials captured before archiving a C2PA-protected RAW.
/// The archive receives a new signature and links the source credential as its
/// parent ingredient, preserving provenance without copying an invalid signature.
nonisolated struct C2PAArchiveSigningConfiguration: Sendable {
    let certificatePath: String
    let privateKeyPEM: String
    let author: String?
    let usesTestCertificate: Bool

    func sign(
        archiveURL: URL,
        parentURL: URL,
        format: RAWArchiveFormat
    ) async throws {
        try await C2PASigningService.signWithParentIngredient(
            imageURL: archiveURL,
            parentURL: parentURL,
            certificatePath: usesTestCertificate ? "" : certificatePath,
            privateKeyPEM: privateKeyPEM,
            author: author?.isEmpty == true ? nil : author,
            actions: [
                C2PAAction(
                    action: format.c2paActionName,
                    description: format.c2paActionDescription
                )
            ]
        )
    }
}
