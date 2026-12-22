import Foundation

/// Frozen policies and validation inputs for one accepted variable operation.
struct VariableMetadataOptions: Sendable {
    let ordinaryMode: MetadataWriteMode
    let credentialMode: MetadataWriteMode
    let rawMode: MetadataWriteMode
    let credentialRawMode: MetadataWriteMode
    let initials: String
    let addJobIDToKeywords: Bool
    let approvedKeywords: [String: String]
    let strictKeywords: Bool

    static func capture() -> Self {
        let lists = ApprovedListService.shared
        let keywordPolicy = lists.policy(for: .keywords)
        return .init(ordinaryMode: .current(forC2PA: false, isRaw: false),
            credentialMode: .current(forC2PA: true, isRaw: false),
            rawMode: .current(forC2PA: false, isRaw: true),
            credentialRawMode: .current(forC2PA: true, isRaw: true),
            initials: AppDefaults.store.string(forKey: UserDefaultsKeys.creatorInitials) ?? "",
            addJobIDToKeywords: AppDefaults.store.bool(forKey: UserDefaultsKeys.addJobIdToKeywords),
            approvedKeywords: keywordPolicy.isActive ? keywordPolicy.canonicalByNormalized : [:],
            strictKeywords: keywordPolicy.isStrict)
    }

    func mode(hasC2PA: Bool, imageURL: URL) -> MetadataWriteMode {
        if SupportedImageFormats.isRaw(url: imageURL) { return hasC2PA ? credentialRawMode : rawMode }
        return hasC2PA ? credentialMode : ordinaryMode
    }

    static func normalizedKeyword(_ value: String) -> String {
        ApprovedKeywordPolicy.normalize(value)
    }
}

struct VariableMetadataResolutionInput: Sendable {
    let metadata: IPTCMetadata
    let imageURL: URL
    let filename: String
    let sequenceIndex: Int
    let options: VariableMetadataOptions
    var voiceMemoTranscriptContext: VoiceMemoTranscriptVariableContext? = nil
}

enum VoiceMemoTranscriptVariablePolicy {
    static let token = "{voiceMemoTranscript}"

    /// Editorial prose destinations that can carry a transcript without coercing it into a
    /// controlled vocabulary, credit/name, identifier, date, URI, or repeatable-list value.
    static let compatibleDestinationFields: Set<MetadataFieldID> = [
        .headline, .description, .extendedDescription, .instructions
    ]

    static func isCompatible(templateFieldKey: String) -> Bool {
        guard let field = MetadataFieldID(rawValue: templateFieldKey) else { return false }
        return compatibleDestinationFields.contains(field)
    }

    static func destinationFields(in metadata: IPTCMetadata) -> [MetadataFieldID] {
        MetadataFieldID.allCases.filter {
            $0.textValue(in: metadata)?.contains(token) == true
        }
    }

    static func validateDestinations(in metadata: IPTCMetadata) throws -> [MetadataFieldID] {
        let destinations = destinationFields(in: metadata)
        let incompatible = destinations.filter { !compatibleDestinationFields.contains($0) }
        guard incompatible.isEmpty else {
            throw VoiceMemoTranscriptVariableError.incompatibleDestinations(incompatible)
        }
        return destinations
    }
}

enum VoiceMemoVariablePreviewAction: String, Equatable, Sendable {
    case append = "Append"
    case replace = "Replace"
    case fillEmpty = "Fill Empty Fields"
    case processExisting = "Process Existing Variables"
}

struct VoiceMemoVariablePreviewField: Identifiable, Equatable, Sendable {
    var id: MetadataFieldID { field }
    let field: MetadataFieldID
    let before: String
    let after: String
    let isTranscriptDestination: Bool
}

struct VoiceMemoVariablePreviewRow: Identifiable, Equatable, Sendable {
    var id: URL { imageURL }
    let imageURL: URL
    let writeDestination: String
    let fields: [VoiceMemoVariablePreviewField]
}

struct VoiceMemoVariableBatchPreview: Identifiable, Equatable, Sendable {
    let id: UUID
    let folderURL: URL
    let action: VoiceMemoVariablePreviewAction
    let rows: [VoiceMemoVariablePreviewRow]

    var affectedImageCount: Int { rows.filter { !$0.fields.isEmpty }.count }
    var affectedFieldCount: Int { rows.reduce(0) { $0 + $1.fields.count } }
}

/// Local transformation shared by the displayed editor and folder processing. It never reads
/// selection or changes a live editor while geocoding/roster work is suspended.
enum VariableMetadataResolver {
    /// Every scalar text field variable resolution expands. `MetadataViewModel.hasVariables`
    /// reads the same list, so a field the resolver handles can never be skipped by the
    /// "has variables" gate (and its literal `{token}` auto-committed).
    nonisolated static let scalarVariableFields: [WritableKeyPath<IPTCMetadata, String?> & Sendable] = [
        \.title, \.description, \.extendedDescription, \.creatorJobTitle, \.descriptionWriter,
        \.credit, \.copyright, \.rightsUsageTerms, \.webStatementOfRights,
        \.digitalImageGUID, \.imageSupplierImageID, \.jobId, \.dateCreated,
        \.city, \.sublocation, \.provinceState, \.country, \.event, \.instructions, \.source
    ]

    static func resolve(_ input: VariableMetadataResolutionInput) async throws -> IPTCMetadata {
        try Task.checkCancellation()
        if requiresVoiceMemoTranscript(input.metadata) {
            _ = try VoiceMemoTranscriptVariablePolicy.validateDestinations(in: input.metadata)
        }
        let interpolator = PresetVariableInterpolator()
        let gps = await interpolator.resolvingGPSPlaceVariables(in: input.metadata)
        try Task.checkCancellation()
        let needsNumber = (try? JSONEncoder().encode(input.metadata))
            .flatMap { String(data: $0, encoding: .utf8) }
            .map { $0.contains("{number}") || $0.contains("(number)") } ?? false
        let number = needsNumber ? await sportsNumber(for: input.imageURL) : ""
        try Task.checkCancellation()
        let reference = interpolator.resolvingSportsNumberVariables(in: gps, number: number)
        return resolveText(reference, input: input)
    }

    static func resolveText(_ reference: IPTCMetadata, input: VariableMetadataResolutionInput) -> IPTCMetadata {
        let interpolator = PresetVariableInterpolator()
        func scalar(_ value: String?) -> String? {
            // GPS and sports-number expansion can already have cleared a token before
            // this pass. Use the same absent-value representation as history replay.
            guard let value, !value.isEmpty else { return nil }
            let resolved = interpolator.resolve(value, filename: input.filename,
                existingMetadata: reference, sequenceIndex: input.sequenceIndex,
                initials: input.options.initials,
                voiceMemoTranscriptContext: input.voiceMemoTranscriptContext,
                replaceMissingVoiceMemoTranscriptWithEmpty: true)
            return resolved.isEmpty ? nil : resolved
        }
        func list(_ values: [String], keywords: Bool = false) -> [String] {
            var result: [String] = []
            var seen = Set<String>()
            for value in values {
                let expanded = scalar(value) ?? ""
                // A literal comma belongs to its original token. Only an actual expansion may
                // introduce multiple values; unrelated list content remains byte-for-byte intact.
                if expanded == value {
                    result.append(value)
                    seen.insert(value)
                    continue
                }
                for part in expanded.components(separatedBy: ",") {
                    let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    let final: String
                    if keywords {
                        if let canonical = input.options.approvedKeywords[VariableMetadataOptions.normalizedKeyword(trimmed)] {
                            final = canonical
                        } else if input.options.strictKeywords { continue }
                        else { final = trimmed }
                    } else { final = trimmed }
                    if seen.insert(final).inserted { result.append(final) }
                }
            }
            return result
        }
        var result = reference
        for field in scalarVariableFields { result[keyPath: field] = scalar(reference[keyPath: field]) }
        if let localizedTitles = reference.localizedTitles {
            result.localizedTitles = localizedTitles.map { title in
                LocalizedMetadataText(
                    languageTag: title.languageTag,
                    value: interpolator.resolve(title.value, filename: input.filename,
                        existingMetadata: reference, sequenceIndex: input.sequenceIndex,
                        initials: input.options.initials,
                        voiceMemoTranscriptContext: input.voiceMemoTranscriptContext,
                        replaceMissingVoiceMemoTranscriptWithEmpty: true)
                )
            }
        }
        let creators = reference.creators.compactMap(scalar)
        result.creators = creators == reference.creators ? reference.creators : IPTCMetadata.normalizedCreators(creators)
        result.keywords = list(reference.keywords, keywords: true)
        result.personShown = list(reference.personShown)
        result.organisationsShownNames = list(reference.organisationsShownNames)
        result.organisationsShownCodes = list(reference.organisationsShownCodes)
        let scenes = list(reference.sceneCodes)
        let subjects = list(reference.subjectCodes)
        result.sceneCodes = scenes == reference.sceneCodes ? reference.sceneCodes : IPTCSceneCode.normalizedValues(scenes)
        result.subjectCodes = subjects == reference.subjectCodes ? reference.subjectCodes : IPTCSubjectCode.normalizedValues(subjects)
        if input.options.addJobIDToKeywords, let job = result.jobId, !job.isEmpty,
           !result.keywords.contains(job) { result.keywords.append(job) }
        return result
    }

    static func requiresVoiceMemoTranscript(_ metadata: IPTCMetadata) -> Bool {
        guard let data = try? JSONEncoder().encode(metadata),
              let document = String(data: data, encoding: .utf8) else { return false }
        return document.contains("{voiceMemoTranscript}")
    }

    private static func sportsNumber(for imageURL: URL) async -> String {
        let folder = imageURL.deletingLastPathComponent()
        let roster = await MatchRosterService.shared.load(for: folder, requestID: UUID())
        guard !Task.isCancelled, case .loaded(let rosterSnapshot) = roster else { return "" }
        let faces = await FaceDataFolderLoadService.shared.loadDocument(folderURL: folder)
        guard !Task.isCancelled, case .complete(let faceSnapshot) = faces else { return "" }
        return SportsCaptionNumberResolver.value(for: imageURL, faceData: faceSnapshot.faceData, match: rosterSnapshot.roster)
    }
}

struct VariableMetadataInputSnapshot: Sendable {
    let baselineSidecar: MetadataSidecar?
    let embeddedMetadata: IPTCMetadata
    let xmpMetadata: IPTCMetadata?
    let hasC2PA: Bool
    let evidence: MetadataSidecarReplayCreationEvidence
}

struct VariableMetadataPhotoOutcome: Sendable {
    let imageURL: URL
    var writeResult: VariableMetadataWriteResult? = nil
    var unchanged = false
    var failure: String? = nil
    var wasCancelled = false
    var completed: Bool { unchanged || writeResult?.completed == true }
}

struct VariableMetadataBatchOutcome: Sendable {
    let requestID: UUID
    let folderURL: URL
    let results: [VariableMetadataPhotoOutcome]
    let unattemptedURLs: [URL]
    let wasCancelled: Bool

    var attention: PendingMetadataWriteBatchAttention? {
        guard wasCancelled || results.contains(where: { !$0.completed }) else { return nil }
        var lines = ["Variables were saved for \(results.filter(\.completed).count) of \(results.count) photos."]
        if wasCancelled { lines.append("Cancelled. \(unattemptedURLs.count) \(unattemptedURLs.count == 1 ? "photo wasn't" : "photos weren't") started.") }
        for item in results where !item.completed {
            let result = item.writeResult
            var detail = "\(item.imageURL.lastPathComponent): " + (item.failure ?? result?.failure ?? "This photo was cancelled or didn't finish.")
            if result?.preparedSidecar != nil { detail += " The filled-in values were kept as unsaved changes." }
            var written: [String] = []
            var uncheckedSidecar = result?.committedButUnverifiedSidecarURL
            if let physical = result?.physicalResult {
                if physical.didWriteEmbedded { written.append("image metadata") }
                if physical.didWriteXMP { written.append("XMP sidecar") }
                uncheckedSidecar = uncheckedSidecar ?? physical.committedButUnverifiedSidecarURL
            }
            if !written.isEmpty { detail += " Already written: " + written.joined(separator: " and ") + "." }
            if result?.physicalResult?.embeddedWriteMayHaveOccurred == true { detail += " Image metadata may already have changed; check it before trying again." }
            if let url = uncheckedSidecar {
                detail += " The app's saved edits for \(url.lastPathComponent.replacingOccurrences(of: ".meta.json", with: "")) couldn't be checked after saving. Reload the folder before editing it again."
            }
            lines.append(detail)
        }
        lines.append("Retry Variable Writes is available until you quit Photo Agent. After reopening, check the unsaved changes and choose Write All Pending to save them; it saves each photo's full metadata, not only the variables.")
        return .init(id: requestID, title: "Variable Processing Needs Attention: \(folderURL.lastPathComponent)",
            message: lines.joined(separator: "\n\n"))
    }
}
