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
    let globalAffixes: [VariableAffixRule]
    let personTitles: [String: String]
    let listSeparators: VariableListSeparatorSettings

    init(
        ordinaryMode: MetadataWriteMode,
        credentialMode: MetadataWriteMode,
        rawMode: MetadataWriteMode,
        credentialRawMode: MetadataWriteMode,
        initials: String,
        addJobIDToKeywords: Bool,
        approvedKeywords: [String: String],
        strictKeywords: Bool,
        globalAffixes: [VariableAffixRule] = [],
        personTitles: [String: String] = [:],
        listSeparators: VariableListSeparatorSettings = .default
    ) {
        self.ordinaryMode = ordinaryMode
        self.credentialMode = credentialMode
        self.rawMode = rawMode
        self.credentialRawMode = credentialRawMode
        self.initials = initials
        self.addJobIDToKeywords = addJobIDToKeywords
        self.approvedKeywords = approvedKeywords
        self.strictKeywords = strictKeywords
        self.globalAffixes = globalAffixes
        self.personTitles = personTitles
        self.listSeparators = listSeparators
    }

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
            strictKeywords: keywordPolicy.isStrict,
            globalAffixes: VariableAffixSettingsStore.loadRules(),
            personTitles: StructuredKeywordService.personShown.allTitlesByNormalizedName(),
            listSeparators: VariableListSeparatorSettingsStore.load())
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
    var existingProvenance: MetadataVariableProvenance? = nil
    var fieldAffixOverridesByFieldKey: [String: [VariableAffixRule]] = [:]
    var templateName: String? = nil
}

struct VariableMetadataResolutionOutput: Sendable {
    let metadata: IPTCMetadata
    let provenance: MetadataVariableProvenance?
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

    var displayName: String {
        switch self {
        case .append: String(localized: "Append")
        case .replace: String(localized: "Replace")
        case .fillEmpty: String(localized: "Fill Empty Fields")
        case .processExisting: String(localized: "Process Existing Variables")
        }
    }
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
        try await resolveWithProvenance(input).metadata
    }

    static func resolveWithProvenance(
        _ input: VariableMetadataResolutionInput,
        placeLookup: PresetVariableInterpolator.PlaceLookup? = nil
    ) async throws -> VariableMetadataResolutionOutput {
        try Task.checkCancellation()
        if requiresVoiceMemoTranscript(input.metadata, provenance: input.existingProvenance) {
            _ = try VoiceMemoTranscriptVariablePolicy.validateDestinations(in: input.metadata)
        }
        let interpolator = PresetVariableInterpolator()
        let allTrackedKeys = MetadataVariableProvenance.trackedFieldKeys

        // Resolve GPS place once if any tracked field, tracked span, or non-scalar field needs {gps:city}/{gps:country}.
        let trackedNeedsGPSPlace = allTrackedKeys.contains { key in
            let text = MetadataVariableProvenance.fieldText(for: key, in: input.metadata)
            let prov = input.existingProvenance?.fieldProvenance(for: key)
            return VariableSpanResolver.containsGPSPlaceToken(in: text, provenance: prov)
        }
        let listStrings = input.metadata.creators + input.metadata.keywords + input.metadata.personShown
            + input.metadata.organisationsShownNames + input.metadata.organisationsShownCodes
            + input.metadata.sceneCodes + input.metadata.subjectCodes
            + (input.metadata.localizedTitles?.map(\.value) ?? [])
        let needsGPSPlace = trackedNeedsGPSPlace || listStrings.contains {
            $0.contains("{gps:city}") || $0.contains("{gps:country}")
        }

        var cachedGPSPlace: (city: String, country: String)? = nil
        var didFetchGPSPlace = false
        let sharedPlaceLookup: PresetVariableInterpolator.PlaceLookup = placeLookup ?? { lat, lon in
            do {
                let location = try await GeocodingService().reverseGeocode(latitude: lat, longitude: lon)
                return (location.city ?? "", location.country ?? "")
            } catch {
                return nil
            }
        }
        if needsGPSPlace, let lat = input.metadata.latitude, let lon = input.metadata.longitude {
            cachedGPSPlace = await sharedPlaceLookup(lat, lon)
            didFetchGPSPlace = true
        }
        try Task.checkCancellation()

        let trackedNeedsNumber = allTrackedKeys.contains { key in
            let text = MetadataVariableProvenance.fieldText(for: key, in: input.metadata)
            let prov = input.existingProvenance?.fieldProvenance(for: key)
            return VariableSpanResolver.containsSportsNumberToken(in: text, provenance: prov)
        }
        let needsNumber = trackedNeedsNumber || listStrings.contains {
            $0.contains("{number}") || $0.contains("(number)")
        }
        let number = needsNumber ? await sportsNumber(for: input.imageURL) : ""
        try Task.checkCancellation()

        let trackedNeedsMatch = allTrackedKeys.contains { key in
            let text = MetadataVariableProvenance.fieldText(for: key, in: input.metadata)
            let prov = input.existingProvenance?.fieldProvenance(for: key)
            return VariableSpanResolver.containsSportsMatchToken(in: text, provenance: prov)
        }
        let needsMatch = trackedNeedsMatch || listStrings.contains { SportsMatchVariables.containsToken(in: $0) }
        let sportsMatch = needsMatch
            ? await sportsMatchVariables(for: input.imageURL, personShown: input.metadata.personShown)
            : SportsMatchVariables.empty
        try Task.checkCancellation()

        // First resolve list/localized/non-scalar fields via existing interpolator path.
        let resolvedGPSPlace = cachedGPSPlace
        let gpsBase = await interpolator.resolvingGPSPlaceVariables(
            in: input.metadata,
            placeLookup: didFetchGPSPlace
                ? { _, _ in resolvedGPSPlace }
                : sharedPlaceLookup
        )
        let referenceBase = interpolator.resolvingSportsMatchVariables(
            in: interpolator.resolvingSportsNumberVariables(in: gpsBase, number: number),
            values: sportsMatch
        )
        var resolved = resolveText(referenceBase, input: input)

        // Now resolve all tracked scalar fields through VariableSpanResolver so provenance spans
        // are captured and re-processed cleanly in dependency order:
        // 1) Non-prose scalar fields FIRST (City, Country, Sublocation, Headline, etc. — no conditional affixes)
        // 2) Prose fields SECOND (Description, Extended Description — with conditional affixes, seeing
        //    the freshly updated City / Country / Sublocation values!).
        let spanResolver = VariableSpanResolver()
        var updatedProvenance = input.existingProvenance ?? MetadataVariableProvenance()

        // Seed tracked fields in `workingReference` from `referenceBase` (where `{gps:*}` and
        // `{number}` are already expanded) so cross-field `{field:...}` references never leak
        // unresolved GPS/number placeholders, then update `workingReference` as each field resolves.
        var workingReference = resolved
        for key in MetadataVariableProvenance.nonProseTrackedFieldKeys {
            let base = MetadataVariableProvenance.fieldText(for: key, in: referenceBase)
            MetadataVariableProvenance.setFieldText(base, for: key, in: &workingReference)
        }
        workingReference.description = referenceBase.description
        workingReference.extendedDescription = referenceBase.extendedDescription

        var nonProseTrackedFieldChanged = false
        for key in MetadataVariableProvenance.nonProseTrackedFieldKeys {
            let inputText = MetadataVariableProvenance.fieldText(for: key, in: input.metadata)
            let existingFieldProv = input.existingProvenance?.fieldProvenance(for: key)
            guard !inputText.isEmpty || existingFieldProv != nil else { continue }
            let context = VariableSpanResolutionContext(
                filename: input.filename,
                existingMetadata: workingReference,
                sequenceIndex: input.sequenceIndex,
                initials: input.options.initials,
                voiceMemoTranscriptContext: input.voiceMemoTranscriptContext,
                replaceMissingVoiceMemoTranscriptWithEmpty: true,
                gpsPlace: cachedGPSPlace,
                sportsNumber: number,
                sportsMatch: sportsMatch,
                globalAffixes: [],
                fieldAffixOverrides: nil,
                applyAffixes: false,
                personTitles: input.options.personTitles,
                listSeparators: input.options.listSeparators,
                templateName: input.templateName
            )
            let fieldResult = spanResolver.reprocess(
                text: inputText,
                provenance: existingFieldProv,
                context: context
            )
            if MetadataVariableProvenance.fieldText(for: key, in: workingReference) != fieldResult.text {
                nonProseTrackedFieldChanged = true
            }
            MetadataVariableProvenance.setFieldText(fieldResult.text, for: key, in: &resolved)
            MetadataVariableProvenance.setFieldText(fieldResult.text, for: key, in: &workingReference)
            updatedProvenance.setFieldProvenance(fieldResult.provenance, for: key)
        }

        // If re-processing a tracked scalar span changed a field (e.g. City updated via a stale
        // {gps:city} span), re-expand list fields against the refreshed scalar values so list
        // items like `{field:city}` don't see stale pre-reprocess text.
        if nonProseTrackedFieldChanged {
            var refreshedListBase = referenceBase
            for key in MetadataVariableProvenance.nonProseTrackedFieldKeys {
                let updatedText = MetadataVariableProvenance.fieldText(for: key, in: workingReference)
                MetadataVariableProvenance.setFieldText(updatedText, for: key, in: &refreshedListBase)
            }
            let refreshedLists = resolveText(refreshedListBase, input: input)
            resolved.keywords = refreshedLists.keywords
            resolved.personShown = refreshedLists.personShown
            resolved.organisationsShownNames = refreshedLists.organisationsShownNames
            resolved.organisationsShownCodes = refreshedLists.organisationsShownCodes
            resolved.sceneCodes = refreshedLists.sceneCodes
            resolved.subjectCodes = refreshedLists.subjectCodes
            resolved.creators = refreshedLists.creators
            workingReference.keywords = refreshedLists.keywords
            workingReference.personShown = refreshedLists.personShown
            workingReference.organisationsShownNames = refreshedLists.organisationsShownNames
            workingReference.organisationsShownCodes = refreshedLists.organisationsShownCodes
            workingReference.sceneCodes = refreshedLists.sceneCodes
            workingReference.subjectCodes = refreshedLists.subjectCodes
            workingReference.creators = refreshedLists.creators
        }

        // Re-apply addJobIDToKeywords in case jobId was updated via a tracked span.
        if input.options.addJobIDToKeywords, let job = resolved.jobId, !job.isEmpty,
           !resolved.keywords.contains(job) {
            resolved.keywords.append(job)
        }

        for key in [MetadataFieldID.description.rawValue, MetadataFieldID.extendedDescription.rawValue] {
            let inputText = MetadataVariableProvenance.fieldText(for: key, in: input.metadata)
            let existingFieldProv = input.existingProvenance?.fieldProvenance(for: key)
            guard !inputText.isEmpty || existingFieldProv != nil else { continue }
            let context = VariableSpanResolutionContext(
                filename: input.filename,
                existingMetadata: workingReference,
                sequenceIndex: input.sequenceIndex,
                initials: input.options.initials,
                voiceMemoTranscriptContext: input.voiceMemoTranscriptContext,
                replaceMissingVoiceMemoTranscriptWithEmpty: true,
                gpsPlace: cachedGPSPlace,
                sportsNumber: number,
                sportsMatch: sportsMatch,
                globalAffixes: input.options.globalAffixes,
                fieldAffixOverrides: input.fieldAffixOverridesByFieldKey[key],
                applyAffixes: true,
                personTitles: input.options.personTitles,
                listSeparators: input.options.listSeparators,
                templateName: input.templateName
            )
            let fieldResult = spanResolver.reprocess(
                text: inputText,
                provenance: existingFieldProv,
                context: context
            )
            MetadataVariableProvenance.setFieldText(fieldResult.text, for: key, in: &resolved)
            MetadataVariableProvenance.setFieldText(fieldResult.text, for: key, in: &workingReference)
            updatedProvenance.setFieldProvenance(fieldResult.provenance, for: key)
        }

        return VariableMetadataResolutionOutput(
            metadata: resolved,
            provenance: updatedProvenance.normalizedForPersistence
        )
    }

    static func resolveText(_ reference: IPTCMetadata, input: VariableMetadataResolutionInput) -> IPTCMetadata {
        let scalarInterpolator = PresetVariableInterpolator(
            personTitles: input.options.personTitles,
            listSeparators: input.options.listSeparators
        )
        let listInterpolator = PresetVariableInterpolator(
            personTitles: input.options.personTitles,
            listSeparators: .default
        )
        func scalar(_ value: String?, using interpolator: PresetVariableInterpolator = scalarInterpolator) -> String? {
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
                let expanded = scalar(value, using: listInterpolator) ?? ""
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
                    value: scalarInterpolator.resolve(title.value, filename: input.filename,
                        existingMetadata: reference, sequenceIndex: input.sequenceIndex,
                        initials: input.options.initials,
                        voiceMemoTranscriptContext: input.voiceMemoTranscriptContext,
                        replaceMissingVoiceMemoTranscriptWithEmpty: true)
                )
            }
        }
        let creators = reference.creators.compactMap { scalar($0) }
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

    static func requiresVoiceMemoTranscript(
        _ metadata: IPTCMetadata,
        provenance: MetadataVariableProvenance? = nil
    ) -> Bool {
        if let provenance {
            for key in MetadataVariableProvenance.trackedFieldKeys {
                if VariableSpanResolver.containsVoiceMemoTranscriptToken(
                    in: nil,
                    provenance: provenance.fieldProvenance(for: key)
                ) {
                    return true
                }
            }
        }
        guard let data = try? JSONEncoder().encode(metadata),
              let document = String(data: data, encoding: .utf8) else { return false }
        return document.contains("{voiceMemoTranscript}")
    }

    /// Team names and category from the folder's match setup, plus the event variables from its
    /// guest list. No setup resolves to empty values.
    private static func sportsMatchVariables(for imageURL: URL, personShown: [String]) async -> SportsMatchVariables {
        let folder = imageURL.deletingLastPathComponent()
        let event = await FolderEventLookup.event(forPhotoFolder: folder)
        let eventValues = EventCaptionVariables(event: event, personShown: personShown)
        let roster = await MatchRosterService.shared.load(for: folder, requestID: UUID())
        guard !Task.isCancelled, case .loaded(let rosterSnapshot) = roster else {
            return SportsMatchVariables(roster: nil, event: eventValues)
        }
        return SportsMatchVariables(roster: rosterSnapshot.roster, event: eventValues)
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
        var lines = [String(localized: "Variables were saved for \(results.filter(\.completed).count) of \(results.count) photos.")]
        if wasCancelled {
            lines.append(unattemptedURLs.count == 1
                ? String(localized: "Cancelled. 1 photo wasn't started.")
                : String(localized: "Cancelled. \(unattemptedURLs.count) photos weren't started."))
        }
        for item in results where !item.completed {
            let result = item.writeResult
            var detail = "\(item.imageURL.lastPathComponent): " + (item.failure ?? result?.failure ?? String(localized: "This photo was cancelled or didn't finish."))
            if result?.preparedSidecar != nil { detail += " " + String(localized: "The filled-in values were kept as unsaved changes.") }
            var written: [String] = []
            var uncheckedSidecar = result?.committedButUnverifiedSidecarURL
            if let physical = result?.physicalResult {
                if physical.didWriteEmbedded { written.append(String(localized: "image metadata")) }
                if physical.didWriteXMP { written.append(String(localized: "XMP sidecar")) }
                uncheckedSidecar = uncheckedSidecar ?? physical.committedButUnverifiedSidecarURL
            }
            if !written.isEmpty {
                let writtenList = written.joined(separator: String(localized: " and ", comment: "Joins two written items: \"image metadata and XMP sidecar\""))
                detail += " " + String(localized: "Already written: \(writtenList).")
            }
            if result?.physicalResult?.embeddedWriteMayHaveOccurred == true { detail += " " + String(localized: "Image metadata may already have changed; check it before trying again.") }
            if let url = uncheckedSidecar {
                let photoName = url.lastPathComponent.replacingOccurrences(of: ".meta.json", with: "")
                detail += " " + String(localized: "The app's saved edits for \(photoName) couldn't be checked after saving. Reload the folder before editing it again.")
            }
            lines.append(detail)
        }
        lines.append(String(localized: "Retry Variable Writes is available until you quit Photo Agent. After reopening, check the unsaved changes and choose Write All Pending to save them; it saves each photo's full metadata, not only the variables."))
        return .init(id: requestID, title: String(localized: "Variable Processing Needs Attention: \(folderURL.lastPathComponent)"),
            message: lines.joined(separator: "\n\n"))
    }
}
