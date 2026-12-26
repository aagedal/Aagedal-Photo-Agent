import Foundation

nonisolated struct PresetVariableInterpolator: Sendable {
    /// Resolves city and country for a coordinate; nil leaves the place tokens unresolved.
    typealias PlaceLookup = @Sendable (Double, Double) async -> (city: String, country: String)?

    private static let gpsCityToken = "{gps:city}"
    private static let gpsCountryToken = "{gps:country}"

    /// Resolves the Sports player/bib number token before ordinary interpolation. Both spellings
    /// are accepted: `(number)` for Photo Mechanic-style caption templates and `{number}` for the
    /// app's variable catalog. An image with multiple confirmed players expands in number order.
    func resolvingSportsNumberVariables(in metadata: IPTCMetadata, number: String) -> IPTCMetadata {
        func replace(_ value: String?) -> String? {
            value?
                .replacingOccurrences(of: "(number)", with: number)
                .replacingOccurrences(of: "{number}", with: number)
        }
        var result = metadata
        result.title = replace(result.title)
        result.description = replace(result.description)
        result.extendedDescription = replace(result.extendedDescription)
        result.creators = IPTCMetadata.normalizedCreators(result.creators.compactMap(replace))
        result.creatorJobTitle = replace(result.creatorJobTitle)
        result.descriptionWriter = replace(result.descriptionWriter)
        result.credit = replace(result.credit)
        result.copyright = replace(result.copyright)
        result.rightsUsageTerms = replace(result.rightsUsageTerms)
        result.webStatementOfRights = replace(result.webStatementOfRights)
        result.digitalImageGUID = replace(result.digitalImageGUID)
        result.imageSupplierImageID = replace(result.imageSupplierImageID)
        result.jobId = replace(result.jobId)
        result.dateCreated = replace(result.dateCreated)
        result.city = replace(result.city)
        result.sublocation = replace(result.sublocation)
        result.provinceState = replace(result.provinceState)
        result.country = replace(result.country)
        result.event = replace(result.event)
        result.instructions = replace(result.instructions)
        result.source = replace(result.source)
        result.keywords = result.keywords.compactMap(replace)
        result.personShown = result.personShown.compactMap(replace)
        result.organisationsShownNames = result.organisationsShownNames.compactMap(replace)
        result.organisationsShownCodes = result.organisationsShownCodes.compactMap(replace)
        result.sceneCodes = result.sceneCodes.compactMap(replace)
        result.subjectCodes = IPTCSubjectCode.normalizedValues(result.subjectCodes.compactMap(replace))
        return result
    }

    /// Resolves the two place-name variables with one reverse-geocode lookup, then returns a
    /// metadata copy that can continue through the normal synchronous variable interpolator.
    /// On lookup failure the tokens are deliberately preserved so processing can be retried.
    /// `placeLookup` replaces the default uncached lookup (Import passes a per-import cache with
    /// a bounded timeout).
    func resolvingGPSPlaceVariables(
        in metadata: IPTCMetadata,
        placeLookup: PlaceLookup? = nil
    ) async -> IPTCMetadata {
        let strings = [
            metadata.title, metadata.description, metadata.extendedDescription,
            metadata.creatorJobTitle, metadata.descriptionWriter,
            metadata.credit, metadata.copyright, metadata.rightsUsageTerms,
            metadata.webStatementOfRights, metadata.digitalImageGUID, metadata.imageSupplierImageID,
            metadata.jobId,
            metadata.dateCreated, metadata.city, metadata.sublocation,
            metadata.provinceState, metadata.country, metadata.event,
            metadata.instructions, metadata.source,
        ].compactMap { $0 } + metadata.creators + metadata.keywords + metadata.personShown
            + metadata.organisationsShownNames + metadata.organisationsShownCodes + metadata.sceneCodes
            + metadata.subjectCodes
            + metadata.mediaTopics.map(\.termIdentifier)
            + metadata.genres.map(\.termIdentifier)
            + metadata.imageSuppliers.flatMap { [$0.identifier, $0.name].compactMap { $0 } }
        guard strings.contains(where: {
            $0.contains(Self.gpsCityToken) || $0.contains(Self.gpsCountryToken)
        }) else { return metadata }
        guard let latitude = metadata.latitude, let longitude = metadata.longitude else {
            return replacingGPSPlaceTokens(in: metadata, city: "", country: "")
        }
        if let placeLookup {
            guard let place = await placeLookup(latitude, longitude) else { return metadata }
            return replacingGPSPlaceTokens(in: metadata, city: place.city, country: place.country)
        }
        do {
            let location = try await GeocodingService().reverseGeocode(
                latitude: latitude,
                longitude: longitude
            )
            return replacingGPSPlaceTokens(
                in: metadata,
                city: location.city ?? "",
                country: location.country ?? ""
            )
        } catch {
            return metadata
        }
    }

    private func replacingGPSPlaceTokens(
        in metadata: IPTCMetadata,
        city: String,
        country: String
    ) -> IPTCMetadata {
        func replace(_ value: String?) -> String? {
            value?
                .replacingOccurrences(of: Self.gpsCityToken, with: city)
                .replacingOccurrences(of: Self.gpsCountryToken, with: country)
        }
        var result = metadata
        result.title = replace(result.title)
        result.description = replace(result.description)
        result.extendedDescription = replace(result.extendedDescription)
        result.creators = IPTCMetadata.normalizedCreators(result.creators.compactMap(replace))
        result.creatorJobTitle = replace(result.creatorJobTitle)
        result.descriptionWriter = replace(result.descriptionWriter)
        result.credit = replace(result.credit)
        result.copyright = replace(result.copyright)
        result.rightsUsageTerms = replace(result.rightsUsageTerms)
        result.webStatementOfRights = replace(result.webStatementOfRights)
        result.digitalImageGUID = replace(result.digitalImageGUID)
        result.imageSupplierImageID = replace(result.imageSupplierImageID)
        result.jobId = replace(result.jobId)
        result.dateCreated = replace(result.dateCreated)
        result.city = replace(result.city)
        result.sublocation = replace(result.sublocation)
        result.provinceState = replace(result.provinceState)
        result.country = replace(result.country)
        result.event = replace(result.event)
        result.instructions = replace(result.instructions)
        result.source = replace(result.source)
        result.keywords = result.keywords.compactMap { replace($0) }
        result.personShown = result.personShown.compactMap { replace($0) }
        result.organisationsShownNames = result.organisationsShownNames.compactMap { replace($0) }
        result.organisationsShownCodes = result.organisationsShownCodes.compactMap { replace($0) }
        result.sceneCodes = result.sceneCodes.compactMap { replace($0) }
        result.subjectCodes = IPTCSubjectCode.normalizedValues(result.subjectCodes.compactMap { replace($0) })
        result.imageSuppliers = EditorialImageSupplier.normalizedValues(
            result.imageSuppliers.map {
                EditorialImageSupplier(identifier: replace($0.identifier), name: replace($0.name))
            }
        )
        return result
    }

    /// Resolves template variables in a string.
    /// Supported variables:
    /// - `{date}` — today's date in default format (e.g., "Jan 27, 2026")
    /// - `{date:FORMAT}` — today's date with custom DateFormatter format (e.g., `{date:dd.MM.yyyy}`)
    ///   Friendly aliases are also supported: `YYYYMMDD`, `DDMMYYYY`, `YYYY-MM-DD`, `DD-MM-YYYY`.
    /// - `{dateCreated}` — Date Created from metadata, date only (e.g., "Mar 15, 2024")
    /// - `{dateCreated:FORMAT}` — Date Created with custom format (e.g., `{dateCreated:dd.MM.yyyy}`)
    ///   Friendly aliases are also supported: `YYYYMMDD`, `DDMMYYYY`, `YYYY-MM-DD`, `DD-MM-YYYY`.
    /// - `{dateCaptured}` — EXIF DateTimeOriginal, date only (e.g., "Mar 15, 2024")
    /// - `{dateCaptured:FORMAT}` — DateTimeOriginal with custom format (e.g., `{dateCaptured:yyyy-MM-dd}`)
    ///   Friendly aliases are also supported: `YYYYMMDD`, `DDMMYYYY`, `YYYY-MM-DD`, `DD-MM-YYYY`.
    /// - `{filename}` — filename of the target image (without extension)
    /// - `{initials}` — the user's initials from Settings (empty if unset)
    /// - `{persons}` — comma-separated list of Person Shown names
    /// - `{keywords}` — comma-separated list of keywords
    /// - `{gps}` — latitude and longitude in decimal degrees (six decimal places)
    /// - `{latitude}` / `{longitude}` — individual decimal-degree GPS coordinates
    /// - `{gps:city}` / `{gps:country}` — reverse-geocoded place names
    /// - `{seq}` — 1-based sequence number for batch processing
    /// - `{seq:N}` — zero-padded sequence number (e.g., `{seq:3}` produces "001", "002", …)
    /// - `{voiceMemoTranscript}` — saved text from an exact-audio-bound
    ///   voice-memo transcript context. Without that context the token remains unresolved.
    /// - `{field:FIELDNAME}` — value from existing metadata (case-insensitive, matches key or label)
    func resolve(
        _ template: String,
        filename: String = "",
        existingMetadata: IPTCMetadata? = nil,
        sequenceIndex: Int = 1,
        initials: String = "",
        voiceMemoTranscriptContext: VoiceMemoTranscriptVariableContext? = nil,
        replaceMissingVoiceMemoTranscriptWithEmpty: Bool = false
    ) -> String {
        resolve(
            template,
            filename: filename,
            existingMetadata: existingMetadata,
            sequenceIndex: sequenceIndex,
            initials: initials,
            voiceMemoTranscriptContext: voiceMemoTranscriptContext,
            replaceMissingVoiceMemoTranscriptWithEmpty: replaceMissingVoiceMemoTranscriptWithEmpty,
            visitedFields: [],
            fieldBudget: FieldExpansionBudget()
        )
    }

    /// Widest `{seq:N}` honoured. A width from a synced template or a photo's own field could
    /// otherwise ask `String(format:)` for gigabytes (or overflow it and crash).
    static let maximumSequenceWidth = 12

    /// Caps nested `{field:…}` expansions per top-level resolve. Cycles are already stopped by
    /// `visitedFields`, but a photo whose fields each reference the next one twice doubles the
    /// work per level; past the budget a field's value is inserted as written.
    private final class FieldExpansionBudget {
        var remaining = 64
    }

    /// One resolved value is copied into every occurrence of its token, so even a bounded number
    /// of expansions can double the text per level. An expansion that would push the text past
    /// this many UTF-8 bytes keeps the field's value as written instead.
    static let maximumExpandedFieldBytes = 256 * 1024

    /// `visitedFields` tracks the chain of `{field:…}` names currently being
    /// expanded so a field that references another field (which may itself hold
    /// variables) can be resolved recursively without looping on a cycle.
    private func resolve(
        _ template: String,
        filename: String,
        existingMetadata: IPTCMetadata?,
        sequenceIndex: Int,
        initials: String,
        voiceMemoTranscriptContext: VoiceMemoTranscriptVariableContext?,
        replaceMissingVoiceMemoTranscriptWithEmpty: Bool,
        visitedFields: Set<String>,
        fieldBudget: FieldExpansionBudget
    ) -> String {
        var result = template

        // {initials}
        result = result.replacingOccurrences(of: "{initials}", with: initials)

        // {date} and {date:FORMAT}
        result = resolveDate(in: result)

        // {dateCreated}, {dateCreated:FORMAT}, {dateCaptured}, {dateCaptured:FORMAT}
        result = resolveMetadataDate(in: result, tag: "dateCreated", raw: existingMetadata?.dateCreated)
        result = resolveMetadataDate(in: result, tag: "dateCaptured", raw: existingMetadata?.captureDate)

        // {filename}
        let nameWithoutExt = (filename as NSString).deletingPathExtension
        result = result.replacingOccurrences(of: "{filename}", with: nameWithoutExt)

        // {seq} and {seq:N}
        result = resolveSequence(in: result, index: sequenceIndex)

        // {persons} shorthand
        if let metadata = existingMetadata {
            result = result.replacingOccurrences(
                of: "{persons}",
                with: metadata.personShown.joined(separator: ", ")
            )
            // {keywords} shorthand
            result = result.replacingOccurrences(
                of: "{keywords}",
                with: metadata.keywords.joined(separator: ", ")
            )
            result = resolveGPS(in: result, metadata: metadata)
        } else {
            result = result.replacingOccurrences(of: "{persons}", with: "")
            result = result.replacingOccurrences(of: "{keywords}", with: "")
            result = result.replacingOccurrences(of: "{gps}", with: "")
            result = result.replacingOccurrences(of: "{latitude}", with: "")
            result = result.replacingOccurrences(of: "{longitude}", with: "")
        }

        // {field:FIELDNAME}
        result = resolveFields(
            in: result,
            metadata: existingMetadata,
            filename: filename,
            sequenceIndex: sequenceIndex,
            initials: initials,
            voiceMemoTranscriptContext: voiceMemoTranscriptContext,
            replaceMissingVoiceMemoTranscriptWithEmpty: replaceMissingVoiceMemoTranscriptWithEmpty,
            visitedFields: visitedFields,
            fieldBudget: fieldBudget
        )

        // Resolve this last. Reviewed speech is literal user-approved content: braces spoken or
        // typed into it must never become executable template syntax in the same interpolation.
        if let voiceMemoTranscriptContext {
            result = result.replacingOccurrences(
                of: "{voiceMemoTranscript}",
                with: voiceMemoTranscriptContext.reviewedText
            )
        } else if replaceMissingVoiceMemoTranscriptWithEmpty {
            result = result.replacingOccurrences(
                of: "{voiceMemoTranscript}",
                with: ""
            )
        }

        return result
    }

    private func resolveGPS(in template: String, metadata: IPTCMetadata) -> String {
        var result = template
        let latitude = metadata.latitude.map { String(format: "%.6f", $0) } ?? ""
        let longitude = metadata.longitude.map { String(format: "%.6f", $0) } ?? ""
        let coordinate = latitude.isEmpty || longitude.isEmpty
            ? ""
            : "\(latitude), \(longitude)"
        result = result.replacingOccurrences(of: "{gps}", with: coordinate)
        result = result.replacingOccurrences(of: "{latitude}", with: latitude)
        result = result.replacingOccurrences(of: "{longitude}", with: longitude)
        return result
    }

    /// Resolves `{tag}` and `{tag:FORMAT}` for a metadata date string.
    /// Parses the raw EXIF/IPTC date and outputs date-only by default,
    /// or applies a custom DateFormatter format when specified.
    private func resolveMetadataDate(in template: String, tag: String, raw: String?) -> String {
        var result = template
        let parsedDate = parseMetadataDate(raw)

        // {tag:FORMAT} — custom format (resolve before plain {tag})
        let prefix = "{\(tag):"
        var searchStart = result.startIndex
        while searchStart < result.endIndex,
              let startRange = result.range(of: prefix, range: searchStart..<result.endIndex) {
            guard let endRange = result.range(of: "}", range: startRange.upperBound..<result.endIndex) else { break }
            let format = String(result[startRange.upperBound..<endRange.lowerBound])
            let fullRange = startRange.lowerBound..<endRange.upperBound
            let replacement: String
            if let date = parsedDate {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = canonicalDateFormat(format)
                replacement = formatter.string(from: date)
            } else {
                replacement = ""
            }
            let offset = result.distance(from: result.startIndex, to: fullRange.lowerBound)
            result.replaceSubrange(fullRange, with: replacement)
            searchStart = result.index(result.startIndex, offsetBy: offset + replacement.count)
        }

        // {tag} — date only, medium style
        let plain = "{\(tag)}"
        if result.contains(plain) {
            if let date = parsedDate {
                let formatter = DateFormatter()
                formatter.dateStyle = .medium
                formatter.timeStyle = .none
                result = result.replacingOccurrences(of: plain, with: formatter.string(from: date))
            } else {
                result = result.replacingOccurrences(of: plain, with: "")
            }
        }

        return result
    }

    /// Parses common EXIF/IPTC date string formats into a Date.
    /// Handles: "2024:03:15 14:30:45", "2024:03:15 14:30:45+02:00",
    /// "2024-03-15T14:30:45", "2024-03-15", "2024:03:15", etc.
    private func parseMetadataDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Handle trailing UTC 'Z' explicitly in GMT/UTC (with or without fractional seconds).
        if trimmed.hasSuffix("Z") || trimmed.hasSuffix("z") {
            let isoFractional = ISO8601DateFormatter()
            isoFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = isoFractional.date(from: trimmed) { return date }

            let isoStandard = ISO8601DateFormatter()
            isoStandard.formatOptions = [.withInternetDateTime]
            if let date = isoStandard.date(from: trimmed) { return date }

            let utcFormatter = DateFormatter()
            utcFormatter.locale = Locale(identifier: "en_US_POSIX")
            utcFormatter.timeZone = TimeZone(secondsFromGMT: 0)
            let utcFormats = [
                "yyyy:MM:dd HH:mm:ss.SSS'Z'",
                "yyyy:MM:dd HH:mm:ss'Z'",
                "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'",
                "yyyy-MM-dd'T'HH:mm:ss'Z'",
                "yyyy-MM-dd HH:mm:ss.SSS'Z'",
                "yyyy-MM-dd HH:mm:ss'Z'",
            ]
            for format in utcFormats {
                utcFormatter.dateFormat = format
                if let date = utcFormatter.date(from: trimmed) {
                    return date
                }
            }
        }

        let formats = [
            "yyyy:MM:dd HH:mm:ss.SSSxxx", // EXIF with fractional seconds & timezone offset
            "yyyy:MM:dd HH:mm:ssxxx",     // EXIF with timezone offset
            "yyyy:MM:dd HH:mm:ss.SSS",    // EXIF with fractional seconds
            "yyyy:MM:dd HH:mm:ss",        // EXIF standard
            "yyyy-MM-dd'T'HH:mm:ss.SSSxxx", // ISO 8601 with fractional seconds & timezone
            "yyyy-MM-dd'T'HH:mm:ssxxx",   // ISO 8601 with timezone
            "yyyy-MM-dd'T'HH:mm:ss.SSS",  // ISO 8601 with fractional seconds
            "yyyy-MM-dd'T'HH:mm:ss",      // ISO 8601
            "yyyy-MM-dd HH:mm:ss.SSS",    // Dash-separated with fractional seconds
            "yyyy-MM-dd HH:mm:ss",        // Dash-separated with time
            "yyyy:MM:dd",                 // Date only, colon
            "yyyy-MM-dd",                 // Date only, dash
        ]

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in formats {
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return date
            }
        }

        return nil
    }

    private func resolveSequence(in template: String, index: Int) -> String {
        var result = template

        // {seq:N} — zero-padded to N digits (resolve before plain {seq})
        let padPattern = /\{seq:(\d+)\}/
        for match in result.matches(of: padPattern) {
            let width = min(Int(String(match.1)) ?? Self.maximumSequenceWidth, Self.maximumSequenceWidth)
            let padded = String(format: "%0\(width)ld", index)
            result = result.replacingOccurrences(of: String(match.0), with: padded)
        }

        // {seq} — plain number
        result = result.replacingOccurrences(of: "{seq}", with: String(index))

        return result
    }

    private func resolveDate(in template: String) -> String {
        var result = template

        // {date:FORMAT}
        let formatPattern = /\{date:([^}]+)\}/
        for match in result.matches(of: formatPattern) {
            let format = String(match.1)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = canonicalDateFormat(format)
            let dateStr = formatter.string(from: Date())
            result = result.replacingOccurrences(of: String(match.0), with: dateStr)
        }

        // {date} (no format)
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        result = result.replacingOccurrences(of: "{date}", with: formatter.string(from: Date()))

        return result
    }

    private func canonicalDateFormat(_ format: String) -> String {
        switch format.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "YYYYMMDD": return "yyyyMMdd"
        case "DDMMYYYY": return "ddMMyyyy"
        case "YYYY-MM-DD": return "yyyy-MM-dd"
        case "DD-MM-YYYY": return "dd-MM-yyyy"
        default: return format
        }
    }

    private func resolveFields(
        in template: String,
        metadata: IPTCMetadata?,
        filename: String,
        sequenceIndex: Int,
        initials: String,
        voiceMemoTranscriptContext: VoiceMemoTranscriptVariableContext?,
        replaceMissingVoiceMemoTranscriptWithEmpty: Bool,
        visitedFields: Set<String>,
        fieldBudget: FieldExpansionBudget
    ) -> String {
        var result = template
        let fieldPattern = /\{field:([^}]+)\}/

        var handledTokens = Set<String>()
        for match in result.matches(of: fieldPattern) {
            let token = String(match.0)
            // Every occurrence of a token is replaced at once; a repeat has nothing left to do.
            guard handledTokens.insert(token).inserted else { continue }
            let fieldName = String(match.1)
            let rawValue = fieldValue(for: fieldName, from: metadata)
            var value = rawValue
            // A referenced field may itself contain variables (e.g. event =
            // "{date}", or another {field:…}). Resolve them recursively, keyed
            // by normalized name so a reference cycle stops instead of looping.
            let key = normalizeFieldName(fieldName)
            if !value.isEmpty, !visitedFields.contains(key), fieldBudget.remaining > 0 {
                fieldBudget.remaining -= 1
                value = resolve(
                    value,
                    filename: filename,
                    existingMetadata: metadata,
                    sequenceIndex: sequenceIndex,
                    initials: initials,
                    voiceMemoTranscriptContext: voiceMemoTranscriptContext,
                    replaceMissingVoiceMemoTranscriptWithEmpty: replaceMissingVoiceMemoTranscriptWithEmpty,
                    visitedFields: visitedFields.union([key]),
                    fieldBudget: fieldBudget
                )
            }
            let expanded = result.replacingOccurrences(of: token, with: value)
            result = expanded.utf8.count > Self.maximumExpandedFieldBytes
                ? result.replacingOccurrences(of: token, with: rawValue)
                : expanded
        }

        return result
    }

    /// Normalizes a field name so lookups (and cycle keys) accept both keys and
    /// labels, case-insensitively and ignoring spaces/dashes/underscores.
    private func normalizeFieldName(_ name: String) -> String {
        name.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
    }

    /// Matches field by key or display label, case-insensitive.
    private func fieldValue(for name: String, from metadata: IPTCMetadata?) -> String {
        guard let metadata else { return "" }

        // Build a lookup that accepts both keys and labels
        let normalized = normalizeFieldName(name)

        switch normalized {
        case "title": return metadata.title ?? ""
        case "description": return metadata.description ?? ""
        case "extendeddescription": return metadata.extendedDescription ?? ""
        case "keywords": return metadata.keywords.joined(separator: ", ")
        case "personshown", "persons": return metadata.personShown.joined(separator: ", ")
        case "organisationshownname", "organisationsshownnames":
            return metadata.organisationsShownNames.joined(separator: ", ")
        case "organisationshowncode", "organisationsshowncodes":
            return metadata.organisationsShownCodes.joined(separator: ", ")
        case "scenecode", "scenecodes", "scene":
            return metadata.sceneCodes.joined(separator: ", ")
        case "subjectcode", "subjectcodes":
            return metadata.subjectCodes.joined(separator: ", ")
        case "mediatopic", "mediatopics", "aboutcvterm":
            return metadata.mediaTopics.map(\.termIdentifier).joined(separator: ", ")
        case "genre", "genres":
            return metadata.genres.map(\.termIdentifier).joined(separator: ", ")
        case "creator": return metadata.creators.joined(separator: ", ")
        case "creatorjobtitle", "authorsposition": return metadata.creatorJobTitle ?? ""
        case "descriptionwriter", "captionwriter": return metadata.descriptionWriter ?? ""
        case "credit": return metadata.credit ?? ""
        case "copyright": return metadata.copyright ?? ""
        case "rightsusageterms", "usageterms": return metadata.rightsUsageTerms ?? ""
        case "webstatementofrights", "webstatement": return metadata.webStatementOfRights ?? ""
        case "digitalimageguid", "digimageguid": return metadata.digitalImageGUID ?? ""
        case "imagesupplierimageid", "supplierimageid": return metadata.imageSupplierImageID ?? ""
        case "imagesupplier", "imagesuppliers":
            return EditorialImageSupplier.canonicalJSONString(for: metadata.imageSuppliers) ?? ""
        case "jobid": return metadata.jobId ?? ""
        case "datecreated": return metadata.dateCreated ?? ""
        case "city": return metadata.city ?? ""
        case "sublocation", "location": return metadata.sublocation ?? ""
        case "provincestate", "state", "province": return metadata.provinceState ?? ""
        case "country": return metadata.country ?? ""
        case "countrycode": return metadata.countryCode ?? ""
        case "gps", "gpscoordinates":
            guard let latitude = metadata.latitude, let longitude = metadata.longitude else { return "" }
            return String(format: "%.6f, %.6f", latitude, longitude)
        case "latitude", "gpslatitude":
            return metadata.latitude.map { String(format: "%.6f", $0) } ?? ""
        case "longitude", "gpslongitude":
            return metadata.longitude.map { String(format: "%.6f", $0) } ?? ""
        case "event": return metadata.event ?? ""
        case "instructions": return metadata.instructions ?? ""
        case "source": return metadata.source ?? ""
        case "digitalsourcetype": return metadata.digitalSourceType?.displayName ?? ""
        case "urgency": return metadata.urgency.map(String.init) ?? ""
        default: return ""
        }
    }
}
