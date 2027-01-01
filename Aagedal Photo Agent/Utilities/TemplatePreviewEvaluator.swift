import Foundation

/// Built-in sample photo scenarios for live-previewing a `MetadataTemplate` inside
/// `TemplateEditorView`.
nonisolated enum TemplatePreviewSamplePreset: String, CaseIterable, Identifiable, Sendable {
    case typical
    case sparse
    case sports

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .typical: String(localized: "Typical Photo")
        case .sparse: String(localized: "Minimal / Missing Fields")
        case .sports: String(localized: "Sports")
        }
    }

    var shortDescription: String {
        switch self {
        case .typical: String(localized: "Populated editorial photo with people, location, GPS, and voice memo")
        case .sparse: String(localized: "Only filename, capture date, and GPS — tests empty variables and conditional affixes")
        case .sports: String(localized: "Match photo with jersey number (9), players, and stadium context")
        }
    }

    func makeInput(defaultInitials: String = "") -> TemplatePreviewSampleInput {
        let resolvedInitials = defaultInitials.isEmpty ? "TA" : defaultInitials
        switch self {
        case .typical:
            return TemplatePreviewSampleInput(
                filename: "IMG_4023.ARW",
                sequenceIndex: 1,
                initials: resolvedInitials,
                title: "Press conference at City Hall",
                description: "Opening remarks from the podium.",
                extendedDescription: "",
                personShown: "Jonas Gahr Støre, Jørgen Oksvold",
                keywords: "politics, press conference, Oslo",
                city: "Oslo",
                sublocation: "City Hall",
                provinceState: "Oslo",
                country: "Norway",
                countryCode: "NOR",
                event: "Press Conference",
                creator: "Alex Rivera",
                creatorJobTitle: "Staff Photographer",
                descriptionWriter: resolvedInitials,
                credit: "Photo Agent Press",
                copyright: "© 2026 Photo Agent Press",
                jobId: "JOB-2026-042",
                dateCreated: "2026-03-15",
                captureDate: "2026:03:15 14:30:45",
                hasGPS: true,
                latitude: 59.913900,
                longitude: 10.752200,
                gpsCity: "Oslo",
                gpsCountry: "Norway",
                voiceMemoTranscript: "The prime minister addresses reporters outside City Hall.",
                sportsNumber: "9",
                sportsMatch: SportsMatchVariables(
                    team1: "", team2: "", category: nil,
                    event: EventCaptionVariables(
                        eventName: "Press Conference",
                        venue: "City Hall, Oslo",
                        guestRoles: ["Prime Minister"],
                        guestAffiliations: ["Government"]
                    )
                )
            )
        case .sparse:
            return TemplatePreviewSampleInput(
                filename: "IMG_4024.ARW",
                sequenceIndex: 2,
                initials: resolvedInitials,
                title: "",
                description: "",
                extendedDescription: "",
                personShown: "",
                keywords: "",
                city: "",
                sublocation: "",
                provinceState: "",
                country: "",
                countryCode: "",
                event: "",
                creator: "",
                creatorJobTitle: "",
                descriptionWriter: "",
                credit: "",
                copyright: "",
                jobId: "",
                dateCreated: "",
                captureDate: "2026:03:15 14:35:10",
                hasGPS: true,
                latitude: 59.913900,
                longitude: 10.752200,
                gpsCity: "Oslo",
                gpsCountry: "Norway",
                voiceMemoTranscript: "",
                sportsNumber: ""
            )
        case .sports:
            return TemplatePreviewSampleInput(
                filename: "SPT_0198.ARW",
                sequenceIndex: 1,
                initials: resolvedInitials,
                title: "",
                description: "",
                extendedDescription: "",
                personShown: "Erling Braut Haaland, Martin Ødegaard",
                keywords: "football, match, Norway",
                city: "Oslo",
                sublocation: "Ullevaal Stadion",
                provinceState: "Oslo",
                country: "Norway",
                countryCode: "NOR",
                event: "UEFA Nations League",
                creator: "Alex Rivera",
                creatorJobTitle: "Sports Photographer",
                descriptionWriter: resolvedInitials,
                credit: "Photo Agent Sports",
                copyright: "© 2026 Photo Agent Sports",
                jobId: "SPT-2026-109",
                dateCreated: "2026-09-06",
                captureDate: "2026:09:06 20:45:12",
                hasGPS: true,
                latitude: 59.949100,
                longitude: 10.734400,
                gpsCity: "Oslo",
                gpsCountry: "Norway",
                voiceMemoTranscript: "Haaland celebrates after scoring in the second half.",
                sportsNumber: "9",
                sportsMatch: SportsMatchVariables(team1: "Norway", team2: "Italy", category: .men)
            )
        }
    }
}

/// Editable example photo metadata & context used to preview a metadata template live.
nonisolated struct TemplatePreviewSampleInput: Equatable, Sendable {
    var filename: String
    var sequenceIndex: Int
    var initials: String
    var title: String
    var description: String
    var extendedDescription: String
    var personShown: String
    var keywords: String
    var city: String
    var sublocation: String
    var provinceState: String
    var country: String
    var countryCode: String
    var event: String
    var creator: String
    var creatorJobTitle: String
    var descriptionWriter: String
    var credit: String
    var copyright: String
    var jobId: String
    var dateCreated: String
    var captureDate: String
    var hasGPS: Bool
    var latitude: Double
    var longitude: Double
    var gpsCity: String
    var gpsCountry: String
    var voiceMemoTranscript: String
    var sportsNumber: String
    /// Sample match setup for `{team1}`, `{team2}`, `{match}` and `{teamCategory…}`.
    var sportsMatch: SportsMatchVariables = .empty

    /// Fallback sample titles for `{persons:title*}` tokens when the user's real Structured Person
    /// Shown list doesn't already define titles for the sample names.
    static let samplePersonTitles: [String: String] = [
        VariableListSeparatorSettings.normalizedPersonKey("Jonas Gahr Støre"): "statsminister",
        VariableListSeparatorSettings.normalizedPersonKey("Jørgen Oksvold"): "innsatsleder",
        VariableListSeparatorSettings.normalizedPersonKey("Erling Braut Haaland"): "striker",
        VariableListSeparatorSettings.normalizedPersonKey("Martin Ødegaard"): "captain",
    ]

    var parsedPersonShown: [String] {
        Self.splitCommaList(personShown)
    }

    var parsedKeywords: [String] {
        Self.splitCommaList(keywords)
    }

    var compactSummary: String {
        var parts: [String] = []
        let trimmedFile = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFile.isEmpty {
            parts.append(trimmedFile)
        }
        let location = [city, country]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
        if !location.isEmpty {
            parts.append(location)
        } else if hasGPS {
            let gpsLoc = [gpsCity, gpsCountry]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: ", ")
            if !gpsLoc.isEmpty {
                parts.append(String(localized: "GPS: \(gpsLoc)"))
            }
        }
        let peopleCount = parsedPersonShown.count
        if peopleCount > 0 {
            parts.append(peopleCount == 1 ? String(localized: "1 person") : String(localized: "\(peopleCount) people"))
        }
        let trimmedNumber = sportsNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNumber.isEmpty {
            parts.append("#\(trimmedNumber)")
        }
        if !voiceMemoTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(String(localized: "Voice memo"))
        }
        return parts.isEmpty ? String(localized: "Empty sample photo") : parts.joined(separator: " · ")
    }

    func toIPTCMetadata() -> IPTCMetadata {
        var metadata = IPTCMetadata()
        metadata.title = Self.nonEmpty(title)
        metadata.description = Self.nonEmpty(description)
        metadata.extendedDescription = Self.nonEmpty(extendedDescription)
        metadata.personShown = parsedPersonShown
        metadata.keywords = parsedKeywords
        metadata.city = Self.nonEmpty(city)
        metadata.sublocation = Self.nonEmpty(sublocation)
        metadata.provinceState = Self.nonEmpty(provinceState)
        metadata.country = Self.nonEmpty(country)
        metadata.countryCode = Self.nonEmpty(countryCode)
        metadata.event = Self.nonEmpty(event)
        metadata.creators = IPTCMetadata.creators(fromTransportValue: creator)
        metadata.creatorJobTitle = Self.nonEmpty(creatorJobTitle)
        metadata.descriptionWriter = Self.nonEmpty(descriptionWriter)
        metadata.credit = Self.nonEmpty(credit)
        metadata.copyright = Self.nonEmpty(copyright)
        metadata.jobId = Self.nonEmpty(jobId)
        metadata.dateCreated = Self.nonEmpty(dateCreated)
        metadata.captureDate = Self.nonEmpty(captureDate)
        if hasGPS {
            metadata.latitude = latitude
            metadata.longitude = longitude
        }
        return metadata
    }

    var voiceMemoContext: VoiceMemoTranscriptVariableContext? {
        let trimmed = voiceMemoTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return VoiceMemoTranscriptVariableContext(
            reviewedText: trimmed,
            generatedAt: Date(timeIntervalSince1970: 0),
            memoByteCount: Int64(trimmed.utf8.count),
            memoSHA256: "preview",
            associationProfileIdentifier: "preview"
        )
    }

    private static func nonEmpty(_ value: String) -> String? {
        value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
    }

    private static func splitCommaList(_ value: String) -> [String] {
        value.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

/// Result of preview-evaluating a single `TemplateField` against a `TemplatePreviewSampleInput`.
nonisolated struct TemplatePreviewFieldResult: Identifiable, Equatable, Sendable {
    let id: UUID
    let fieldKey: String
    let fieldLabel: String
    let beforeText: String
    let appliedText: String
    let resolvedText: String
    let displayText: String
    let spans: [VariableProvenanceSpan]
    let unrecognizedTokens: [String]
    let hasIncompatibleVoiceMemoToken: Bool
    let wasSkippedByFillEmpty: Bool
    let usesCustomAffixes: Bool

    var isUnchanged: Bool {
        beforeText == resolvedText
    }

    var wasCleared: Bool {
        !beforeText.isEmpty && resolvedText.isEmpty && !wasSkippedByFillEmpty
    }

    var emptyVariableTokens: [String] {
        spans.filter(\.isEmptyAnchor).map(\.variableToken)
    }
}

/// Pure, synchronous evaluator that previews what applying a `MetadataTemplate` to an example
/// photo will produce, mirroring production template-application modes and variable resolution
/// dependency order (non-prose fields first, then prose fields with conditional affixes).
enum TemplatePreviewEvaluator {
    private static let commaDelimitedListFieldKeys: Set<String> = [
        "keywords", "personShown", "organisationShownName",
        "organisationShownCode", "sceneCode", "subjectCode"
    ]

    private static let atomicReplaceOnlyKeys: Set<String> = [
        "digitalSourceType", "urgency", "digitalImageGUID",
        "imageSupplierImageID", "dateCreated", "countryCode"
    ]

    static func evaluate(
        template: MetadataTemplate,
        sample: TemplatePreviewSampleInput,
        mode: TemplateApplyMode = .replace,
        resolveVariables: Bool = true,
        globalAffixes: [VariableAffixRule] = [],
        personTitles: [String: String] = [:],
        listSeparators: VariableListSeparatorSettings = .default,
        now: Date = Date()
    ) -> [TemplatePreviewFieldResult] {
        guard !template.fields.isEmpty else { return [] }

        let mergedPersonTitles = TemplatePreviewSampleInput.samplePersonTitles.merging(personTitles) { _, real in real }
        let beforeMetadata = sample.toIPTCMetadata()
        var workingMetadata = beforeMetadata

        var appliedTextByID: [UUID: String] = [:]
        var skippedByFillEmptyIDs: Set<UUID> = []
        var fieldAffixesByKey: [String: [VariableAffixRule]] = [:]

        // Pass 1: Apply every template field to workingMetadata using the chosen TemplateApplyMode.
        for field in template.fields {
            if let overrides = field.variableAffixes, !overrides.isEmpty {
                fieldAffixesByKey[field.fieldKey] = overrides
            }
            let beforeText = fieldText(for: field.fieldKey, in: beforeMetadata)
            let isEmptyBefore = beforeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

            if mode == .fillEmpty {
                let templateIsEmpty = field.templateValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if !isEmptyBefore || templateIsEmpty {
                    skippedByFillEmptyIDs.insert(field.id)
                    appliedTextByID[field.id] = beforeText
                    continue
                }
            }

            applyField(field, to: &workingMetadata, append: mode == .append)
            appliedTextByID[field.id] = fieldText(for: field.fieldKey, in: workingMetadata)
        }

        // Pass 2: Resolve variables in production dependency order when enabled.
        var spansByFieldKey: [String: [VariableProvenanceSpan]] = [:]
        var resolvedMetadata = workingMetadata

        if resolveVariables {
            let gpsPlace: (city: String, country: String)? = sample.hasGPS
                ? (sample.gpsCity, sample.gpsCountry)
                : nil
            let sportsNumber = sample.sportsNumber.trimmingCharacters(in: .whitespacesAndNewlines)
            let voiceMemoContext = sample.voiceMemoContext
            let scalarInterpolator = PresetVariableInterpolator(
                personTitles: mergedPersonTitles,
                listSeparators: listSeparators
            )
            let listInterpolator = PresetVariableInterpolator(
                personTitles: mergedPersonTitles,
                listSeparators: .default
            )
            let spanResolver = VariableSpanResolver()

            // Expand GPS place + sports number on a reference copy BEFORE resolving list and
            // cross-field lookups so {field:city} / {field:event} etc. never leak raw pre-tokens.
            var referenceBase = workingMetadata
            let expandPreTokens: (String) -> String = { value in
                var out = value
                if sample.hasGPS {
                    out = out
                        .replacingOccurrences(of: "{gps:city}", with: sample.gpsCity)
                        .replacingOccurrences(of: "{gps:country}", with: sample.gpsCountry)
                } else {
                    out = out
                        .replacingOccurrences(of: "{gps:city}", with: "")
                        .replacingOccurrences(of: "{gps:country}", with: "")
                }
                out = out
                    .replacingOccurrences(of: "(number)", with: sportsNumber)
                    .replacingOccurrences(of: "{number}", with: sportsNumber)
                return sample.sportsMatch.resolving(in: out)
            }
            for key in MetadataVariableProvenance.nonProseTrackedFieldKeys {
                let raw = MetadataVariableProvenance.fieldText(for: key, in: workingMetadata)
                MetadataVariableProvenance.setFieldText(expandPreTokens(raw), for: key, in: &referenceBase)
            }
            referenceBase.description = workingMetadata.description.map(expandPreTokens)
            referenceBase.extendedDescription = workingMetadata.extendedDescription.map(expandPreTokens)
            if let cc = workingMetadata.countryCode {
                referenceBase.countryCode = expandPreTokens(cc)
            }

            func resolveList(_ values: [String]) -> [String] {
                var result: [String] = []
                var seen = Set<String>()
                for raw in values {
                    let pre = expandPreTokens(raw)
                    let expanded = listInterpolator.resolve(
                        pre,
                        filename: sample.filename,
                        existingMetadata: referenceBase,
                        sequenceIndex: max(1, sample.sequenceIndex),
                        initials: sample.initials,
                        voiceMemoTranscriptContext: voiceMemoContext,
                        replaceMissingVoiceMemoTranscriptWithEmpty: true,
                        now: now
                    )
                    if expanded == raw {
                        if seen.insert(raw).inserted { result.append(raw) }
                        continue
                    }
                    for part in expanded.components(separatedBy: ",") {
                        let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { continue }
                        if seen.insert(trimmed).inserted { result.append(trimmed) }
                    }
                }
                return result
            }

            // Resolve list fields first (keywords, personShown, organisations, codes, creators).
            resolvedMetadata.keywords = resolveList(workingMetadata.keywords)
            resolvedMetadata.personShown = resolveList(workingMetadata.personShown)
            resolvedMetadata.organisationsShownNames = resolveList(workingMetadata.organisationsShownNames)
            resolvedMetadata.organisationsShownCodes = resolveList(workingMetadata.organisationsShownCodes)
            resolvedMetadata.sceneCodes = IPTCSceneCode.normalizedValues(resolveList(workingMetadata.sceneCodes))
            resolvedMetadata.subjectCodes = IPTCSubjectCode.normalizedValues(resolveList(workingMetadata.subjectCodes))
            resolvedMetadata.creators = IPTCMetadata.normalizedCreators(
                workingMetadata.creators.compactMap { raw in
                    let pre = expandPreTokens(raw)
                    let expanded = scalarInterpolator.resolve(
                        pre,
                        filename: sample.filename,
                        existingMetadata: referenceBase,
                        sequenceIndex: max(1, sample.sequenceIndex),
                        initials: sample.initials,
                        voiceMemoTranscriptContext: voiceMemoContext,
                        replaceMissingVoiceMemoTranscriptWithEmpty: true,
                        now: now
                    )
                    return expanded.isEmpty ? nil : expanded
                }
            )
            if let countryCode = workingMetadata.countryCode {
                let pre = expandPreTokens(countryCode)
                let expanded = scalarInterpolator.resolve(
                    pre,
                    filename: sample.filename,
                    existingMetadata: referenceBase,
                    sequenceIndex: max(1, sample.sequenceIndex),
                    initials: sample.initials,
                    voiceMemoTranscriptContext: voiceMemoContext,
                    replaceMissingVoiceMemoTranscriptWithEmpty: true,
                    now: now
                )
                resolvedMetadata.countryCode = ISO3166Country.normalizedAlpha3(expanded) ?? (expanded.isEmpty ? nil : expanded)
            }

            // Seed workingReference for tracked scalar fields.
            referenceBase.keywords = resolvedMetadata.keywords
            referenceBase.personShown = resolvedMetadata.personShown
            referenceBase.organisationsShownNames = resolvedMetadata.organisationsShownNames
            referenceBase.organisationsShownCodes = resolvedMetadata.organisationsShownCodes
            referenceBase.sceneCodes = resolvedMetadata.sceneCodes
            referenceBase.subjectCodes = resolvedMetadata.subjectCodes
            referenceBase.creators = resolvedMetadata.creators
            referenceBase.countryCode = resolvedMetadata.countryCode

            var workingReference = referenceBase

            // Non-prose tracked scalar fields first (no conditional affixes).
            for key in MetadataVariableProvenance.nonProseTrackedFieldKeys {
                let inputText = MetadataVariableProvenance.fieldText(for: key, in: workingMetadata)
                guard !inputText.isEmpty else { continue }
                let context = VariableSpanResolutionContext(
                    filename: sample.filename,
                    existingMetadata: workingReference,
                    sequenceIndex: max(1, sample.sequenceIndex),
                    initials: sample.initials,
                    voiceMemoTranscriptContext: voiceMemoContext,
                    replaceMissingVoiceMemoTranscriptWithEmpty: true,
                    gpsPlace: gpsPlace,
                    sportsNumber: sportsNumber,
                    sportsMatch: sample.sportsMatch,
                    globalAffixes: [],
                    fieldAffixOverrides: nil,
                    applyAffixes: false,
                    personTitles: mergedPersonTitles,
                    listSeparators: listSeparators,
                    templateName: template.name.isEmpty ? nil : template.name,
                    now: now
                )
                let fieldResult = spanResolver.resolveTemplate(inputText, context: context)
                MetadataVariableProvenance.setFieldText(fieldResult.text, for: key, in: &resolvedMetadata)
                MetadataVariableProvenance.setFieldText(fieldResult.text, for: key, in: &workingReference)
                spansByFieldKey[key] = fieldResult.provenance.spans
            }

            // Prose fields second (Description & Extended Description — with conditional affixes).
            for key in [MetadataFieldID.description.rawValue, MetadataFieldID.extendedDescription.rawValue] {
                let inputText = MetadataVariableProvenance.fieldText(for: key, in: workingMetadata)
                guard !inputText.isEmpty else { continue }
                let context = VariableSpanResolutionContext(
                    filename: sample.filename,
                    existingMetadata: workingReference,
                    sequenceIndex: max(1, sample.sequenceIndex),
                    initials: sample.initials,
                    voiceMemoTranscriptContext: voiceMemoContext,
                    replaceMissingVoiceMemoTranscriptWithEmpty: true,
                    gpsPlace: gpsPlace,
                    sportsNumber: sportsNumber,
                    sportsMatch: sample.sportsMatch,
                    globalAffixes: globalAffixes,
                    fieldAffixOverrides: fieldAffixesByKey[key],
                    applyAffixes: true,
                    personTitles: mergedPersonTitles,
                    listSeparators: listSeparators,
                    templateName: template.name.isEmpty ? nil : template.name,
                    now: now
                )
                let fieldResult = spanResolver.resolveTemplate(inputText, context: context)
                MetadataVariableProvenance.setFieldText(fieldResult.text, for: key, in: &resolvedMetadata)
                MetadataVariableProvenance.setFieldText(fieldResult.text, for: key, in: &workingReference)
                spansByFieldKey[key] = fieldResult.provenance.spans
            }

            // For non-tracked list/scalar fields (e.g. keywords, personShown, creator), also compute
            // display spans when the applied text itself contains variables so the UI can highlight them.
            for field in template.fields where spansByFieldKey[field.fieldKey] == nil && field.fieldKey != "imageSupplier" {
                guard !skippedByFillEmptyIDs.contains(field.id) else { continue }
                let applied = appliedTextByID[field.id] ?? ""
                guard !applied.isEmpty else { continue }
                let fieldSeps = commaDelimitedListFieldKeys.contains(field.fieldKey) ? .default : listSeparators
                let context = VariableSpanResolutionContext(
                    filename: sample.filename,
                    existingMetadata: workingReference,
                    sequenceIndex: max(1, sample.sequenceIndex),
                    initials: sample.initials,
                    voiceMemoTranscriptContext: voiceMemoContext,
                    replaceMissingVoiceMemoTranscriptWithEmpty: true,
                    gpsPlace: gpsPlace,
                    sportsNumber: sportsNumber,
                    sportsMatch: sample.sportsMatch,
                    globalAffixes: [],
                    fieldAffixOverrides: nil,
                    applyAffixes: false,
                    personTitles: mergedPersonTitles,
                    listSeparators: fieldSeps,
                    templateName: template.name.isEmpty ? nil : template.name,
                    now: now
                )
                let fieldResult = spanResolver.resolveTemplate(applied, context: context)
                let resolvedDisplay = fieldText(for: field.fieldKey, in: resolvedMetadata)
                if fieldResult.text == resolvedDisplay {
                    spansByFieldKey[field.fieldKey] = fieldResult.provenance.spans
                } else if commaDelimitedListFieldKeys.contains(field.fieldKey) {
                    // For comma-delimited list fields where empty or duplicate items were dropped,
                    // resolve item-by-item so non-empty variable highlights and empty-variable hints
                    // still align with the deduplicated output.
                    let rawItems = splitList(applied)
                    var combinedSpans: [VariableProvenanceSpan] = []
                    var seenItems = Set<String>()
                    var utf16Offset = 0
                    var emittedCount = 0
                    for rawItem in rawItems {
                        let itemResult = spanResolver.resolveTemplate(rawItem, context: context)
                        let parts = itemResult.text.components(separatedBy: ",")
                        if parts.count == 1 {
                            let trimmed = itemResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmed.isEmpty {
                                for var span in itemResult.provenance.spans where span.length == 0 {
                                    span.location = utf16Offset
                                    combinedSpans.append(span)
                                }
                            } else if seenItems.insert(trimmed).inserted {
                                if emittedCount > 0 { utf16Offset += 2 } // ", "
                                let leadingTrim = (itemResult.text as NSString).range(of: trimmed).location
                                let shift = leadingTrim == NSNotFound ? 0 : leadingTrim
                                for var span in itemResult.provenance.spans {
                                    span.location = max(0, span.location - shift) + utf16Offset
                                    combinedSpans.append(span)
                                }
                                utf16Offset += (trimmed as NSString).length
                                emittedCount += 1
                            }
                        } else {
                            // Item expanded into multiple comma-separated entries (e.g. {keywords}).
                            var itemAdded = false
                            let itemStartOffset = utf16Offset + (emittedCount > 0 ? 2 : 0)
                            for part in parts {
                                let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !trimmed.isEmpty, seenItems.insert(trimmed).inserted else { continue }
                                if emittedCount > 0 { utf16Offset += 2 }
                                utf16Offset += (trimmed as NSString).length
                                emittedCount += 1
                                itemAdded = true
                            }
                            if itemAdded, let firstSpan = itemResult.provenance.spans.first {
                                var span = firstSpan
                                span.location = itemStartOffset
                                span.length = max(0, utf16Offset - itemStartOffset)
                                combinedSpans.append(span)
                            } else if !itemAdded {
                                for var span in itemResult.provenance.spans where span.length == 0 {
                                    span.location = utf16Offset
                                    combinedSpans.append(span)
                                }
                            }
                        }
                    }
                    spansByFieldKey[field.fieldKey] = combinedSpans
                } else {
                    // Retain zero-length empty-variable spans so "Empty in sample" hints still appear.
                    let emptyOnly = fieldResult.provenance.spans.filter { $0.length == 0 }
                    if !emptyOnly.isEmpty {
                        spansByFieldKey[field.fieldKey] = emptyOnly
                    }
                }
            }
        }

        // Pass 3: Build per-field preview results in template order.
        return template.fields.map { field in
            let beforeText = fieldText(for: field.fieldKey, in: beforeMetadata)
            let appliedText = appliedTextByID[field.id] ?? beforeText
            let wasSkipped = skippedByFillEmptyIDs.contains(field.id)
            let resolvedText = wasSkipped
                ? beforeText
                : fieldText(for: field.fieldKey, in: resolvedMetadata)
            let displayText = formattedDisplayText(
                for: field.fieldKey,
                rawText: resolvedText,
                metadata: wasSkipped ? beforeMetadata : resolvedMetadata
            )
            let spans = (resolveVariables && !wasSkipped)
                ? (spansByFieldKey[field.fieldKey] ?? [])
                : []
            let unrecognized = unrecognizedVariableTokens(in: field.templateValue)
            let incompatibleVoiceMemo = field.templateValue.contains(VoiceMemoTranscriptVariablePolicy.token)
                && !VoiceMemoTranscriptVariablePolicy.isCompatible(templateFieldKey: field.fieldKey)

            return TemplatePreviewFieldResult(
                id: field.id,
                fieldKey: field.fieldKey,
                fieldLabel: TemplateField.label(for: field.fieldKey),
                beforeText: beforeText,
                appliedText: appliedText,
                resolvedText: resolvedText,
                displayText: displayText,
                spans: spans,
                unrecognizedTokens: unrecognized,
                hasIncompatibleVoiceMemoToken: incompatibleVoiceMemo,
                wasSkippedByFillEmpty: wasSkipped,
                usesCustomAffixes: MetadataVariableProvenance.affixFieldKeys.contains(field.fieldKey)
                    && !(field.variableAffixes?.isEmpty ?? true)
            )
        }
    }

    private static func unrecognizedVariableTokens(in value: String) -> [String] {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[{") || trimmed.hasPrefix("{\"") { return [] }
        return MetadataTemplatePlaceholderDetector.unrecognizedTokens(in: value)
    }

    private static func applyField(
        _ field: TemplateField,
        to metadata: inout IPTCMetadata,
        append: Bool
    ) {
        let value = field.templateValue
        let effectiveAppend = append && !atomicReplaceOnlyKeys.contains(field.fieldKey)
        switch field.fieldKey {
        case "title":
            metadata.title = effectiveAppend ? MetadataTemplateText.appending(metadata.title, value) : (value.isEmpty ? nil : value)
        case "description":
            metadata.description = effectiveAppend ? MetadataTemplateText.appending(metadata.description, value) : (value.isEmpty ? nil : value)
        case "extendedDescription":
            metadata.extendedDescription = effectiveAppend ? MetadataTemplateText.appending(metadata.extendedDescription, value) : (value.isEmpty ? nil : value)
        case "keywords":
            let parsed = splitList(value)
            metadata.keywords = effectiveAppend ? mergeUnique(metadata.keywords, parsed) : deduplicated(parsed)
        case "personShown":
            let parsed = splitList(value)
            metadata.personShown = effectiveAppend ? mergeUnique(metadata.personShown, parsed) : deduplicated(parsed)
        case "organisationShownName":
            let parsed = splitList(value)
            metadata.organisationsShownNames = effectiveAppend ? mergeUnique(metadata.organisationsShownNames, parsed) : deduplicated(parsed)
        case "organisationShownCode":
            let parsed = splitList(value)
            metadata.organisationsShownCodes = effectiveAppend ? mergeUnique(metadata.organisationsShownCodes, parsed) : deduplicated(parsed)
        case "sceneCode":
            let parsed = IPTCSceneCode.normalizedValues(value.components(separatedBy: CharacterSet(charactersIn: ",;")))
            metadata.sceneCodes = effectiveAppend ? mergeUnique(metadata.sceneCodes, parsed) : parsed
        case "subjectCode":
            let parsed = IPTCSubjectCode.normalizedValues(value.components(separatedBy: CharacterSet(charactersIn: ",;")))
            metadata.subjectCodes = effectiveAppend ? IPTCSubjectCode.normalizedValues(metadata.subjectCodes + parsed) : parsed
        case "mediaTopic":
            let parsed = IPTCControlledVocabularyTerm.terms(
                fromTemplateValue: value,
                fallback: { IPTCControlledVocabularyTerm.mediaTopic(metadataValue: $0) }
            )
            metadata.mediaTopics = effectiveAppend
                ? IPTCControlledVocabularyTerm.normalizedValues(metadata.mediaTopics + parsed)
                : parsed
        case "genre":
            let parsed = IPTCControlledVocabularyTerm.terms(
                fromTemplateValue: value,
                fallback: { IPTCControlledVocabularyTerm.genre(metadataValue: $0) }
            )
            metadata.genres = effectiveAppend
                ? IPTCControlledVocabularyTerm.normalizedValues(metadata.genres + parsed)
                : parsed
        case "digitalSourceType":
            metadata.digitalSourceType = DigitalSourceType(metadataValue: value)
        case "urgency":
            metadata.urgency = Int(value)
        case "creator":
            let parsed = IPTCMetadata.creators(fromTransportValue: value)
            metadata.creators = effectiveAppend
                ? IPTCMetadata.normalizedCreators(metadata.creators + parsed)
                : parsed
        case "creatorJobTitle":
            metadata.creatorJobTitle = effectiveAppend ? MetadataTemplateText.appending(metadata.creatorJobTitle, value) : (value.isEmpty ? nil : value)
        case "descriptionWriter":
            metadata.descriptionWriter = effectiveAppend ? MetadataTemplateText.appending(metadata.descriptionWriter, value) : (value.isEmpty ? nil : value)
        case "credit":
            metadata.credit = effectiveAppend ? MetadataTemplateText.appending(metadata.credit, value) : (value.isEmpty ? nil : value)
        case "copyright":
            metadata.copyright = effectiveAppend ? MetadataTemplateText.appending(metadata.copyright, value) : (value.isEmpty ? nil : value)
        case "rightsUsageTerms":
            metadata.rightsUsageTerms = effectiveAppend ? MetadataTemplateText.appending(metadata.rightsUsageTerms, value) : (value.isEmpty ? nil : value)
        case "webStatementOfRights":
            metadata.webStatementOfRights = effectiveAppend ? MetadataTemplateText.appending(metadata.webStatementOfRights, value) : (value.isEmpty ? nil : value)
        case "digitalImageGUID":
            metadata.digitalImageGUID = value.isEmpty ? nil : value
        case "imageSupplierImageID":
            metadata.imageSupplierImageID = value.isEmpty ? nil : value
        case "imageSupplier":
            if let values = EditorialImageSupplier.values(fromTemplateValue: value) {
                metadata.imageSuppliers = effectiveAppend
                    ? EditorialImageSupplier.normalizedValues(metadata.imageSuppliers + values)
                    : values
            } else if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                metadata.imageSuppliers = []
            }
        case "jobId":
            metadata.jobId = effectiveAppend ? MetadataTemplateText.appending(metadata.jobId, value) : (value.isEmpty ? nil : value)
        case "dateCreated":
            if MetadataTemplatePlaceholderDetector.containsPlaceholder(value)
                || (try? EditorialDateCreated(parsing: value)) != nil {
                metadata.dateCreated = value
            }
        case "city":
            metadata.city = effectiveAppend ? MetadataTemplateText.appending(metadata.city, value) : (value.isEmpty ? nil : value)
        case "sublocation":
            metadata.sublocation = effectiveAppend ? MetadataTemplateText.appending(metadata.sublocation, value) : (value.isEmpty ? nil : value)
        case "provinceState":
            metadata.provinceState = effectiveAppend ? MetadataTemplateText.appending(metadata.provinceState, value) : (value.isEmpty ? nil : value)
        case "country":
            metadata.country = effectiveAppend ? MetadataTemplateText.appending(metadata.country, value) : (value.isEmpty ? nil : value)
        case "countryCode":
            if MetadataTemplatePlaceholderDetector.containsPlaceholder(value) {
                metadata.countryCode = value
            } else {
                metadata.countryCode = ISO3166Country.normalizedAlpha3(value) ?? (value.isEmpty ? nil : value)
            }
        case "event":
            metadata.event = effectiveAppend ? MetadataTemplateText.appending(metadata.event, value) : (value.isEmpty ? nil : value)
        case "instructions":
            metadata.instructions = effectiveAppend ? MetadataTemplateText.appending(metadata.instructions, value) : (value.isEmpty ? nil : value)
        case "source":
            metadata.source = effectiveAppend ? MetadataTemplateText.appending(metadata.source, value) : (value.isEmpty ? nil : value)
        default:
            break
        }
    }

    private static func fieldText(for key: String, in metadata: IPTCMetadata) -> String {
        switch key {
        case "title": return metadata.title ?? ""
        case "description": return metadata.description ?? ""
        case "extendedDescription": return metadata.extendedDescription ?? ""
        case "keywords": return metadata.keywords.joined(separator: ", ")
        case "personShown": return metadata.personShown.joined(separator: ", ")
        case "organisationShownName": return metadata.organisationsShownNames.joined(separator: ", ")
        case "organisationShownCode": return metadata.organisationsShownCodes.joined(separator: ", ")
        case "sceneCode": return metadata.sceneCodes.joined(separator: ", ")
        case "subjectCode": return metadata.subjectCodes.joined(separator: ", ")
        case "mediaTopic": return metadata.mediaTopics.map { $0.name ?? $0.termIdentifier }.joined(separator: ", ")
        case "genre": return metadata.genres.map { $0.name ?? $0.termIdentifier }.joined(separator: ", ")
        case "digitalSourceType": return metadata.digitalSourceType?.rawValue ?? ""
        case "urgency": return metadata.urgency.map(String.init) ?? ""
        case "creator": return metadata.creators.joined(separator: ", ")
        case "creatorJobTitle": return metadata.creatorJobTitle ?? ""
        case "descriptionWriter": return metadata.descriptionWriter ?? ""
        case "credit": return metadata.credit ?? ""
        case "copyright": return metadata.copyright ?? ""
        case "rightsUsageTerms": return metadata.rightsUsageTerms ?? ""
        case "webStatementOfRights": return metadata.webStatementOfRights ?? ""
        case "digitalImageGUID": return metadata.digitalImageGUID ?? ""
        case "imageSupplierImageID": return metadata.imageSupplierImageID ?? ""
        case "imageSupplier": return EditorialImageSupplier.canonicalJSONString(for: metadata.imageSuppliers) ?? ""
        case "jobId": return metadata.jobId ?? ""
        case "dateCreated": return metadata.dateCreated ?? ""
        case "city": return metadata.city ?? ""
        case "sublocation": return metadata.sublocation ?? ""
        case "provinceState": return metadata.provinceState ?? ""
        case "country": return metadata.country ?? ""
        case "countryCode": return metadata.countryCode ?? ""
        case "event": return metadata.event ?? ""
        case "instructions": return metadata.instructions ?? ""
        case "source": return metadata.source ?? ""
        default: return ""
        }
    }

    private static func formattedDisplayText(
        for key: String,
        rawText: String,
        metadata: IPTCMetadata
    ) -> String {
        switch key {
        case "digitalSourceType":
            return metadata.digitalSourceType?.displayName ?? rawText
        case "urgency":
            guard let urgency = metadata.urgency else { return rawText }
            if urgency == 1 { return String(localized: "1 — Most urgent") }
            if urgency == 8 { return String(localized: "8 — Least urgent") }
            return String(urgency)
        case "imageSupplier":
            guard !metadata.imageSuppliers.isEmpty else { return rawText }
            return metadata.imageSuppliers.map { supplier in
                let parts = [supplier.name, supplier.identifier].compactMap { $0 }.filter { !$0.isEmpty }
                return parts.joined(separator: " · ")
            }.joined(separator: "; ")
        default:
            return rawText
        }
    }

    private static func splitList(_ value: String) -> [String] {
        value.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func deduplicated(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    private static func mergeUnique(_ existing: [String], _ incoming: [String]) -> [String] {
        var seen = Set(existing)
        return existing + incoming.filter { seen.insert($0).inserted }
    }
}
