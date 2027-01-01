import Foundation

/// Inputs for single-pass variable resolution with span tracking and conditional affixes.
nonisolated struct VariableSpanResolutionContext: Sendable {
    var filename: String = ""
    var existingMetadata: IPTCMetadata? = nil
    var sequenceIndex: Int = 1
    var initials: String = ""
    var voiceMemoTranscriptContext: VoiceMemoTranscriptVariableContext? = nil
    var replaceMissingVoiceMemoTranscriptWithEmpty: Bool = false
    /// Reverse-geocoded place names for `{gps:city}` / `{gps:country}`.
    /// When `nil` AND coordinates exist in `existingMetadata`, place tokens remain unresolved literals
    /// (matching `PresetVariableInterpolator` retry behavior). When coordinates are absent, they resolve to `""`.
    var gpsPlace: (city: String, country: String)? = nil
    /// Confirmed sports jersey/bib number for `(number)` / `{number}`.
    var sportsNumber: String? = nil
    /// Team names and category from the folder's match setup for `{team1}`, `{team2}`, `{match}`
    /// and `{teamCategory…}`. `nil` means not looked up: existing spans keep their value.
    var sportsMatch: SportsMatchVariables? = nil
    /// Global conditional prefix/suffix rules from Settings (applied only to Description & Extended Description).
    var globalAffixes: [VariableAffixRule] = []
    /// Optional per-template field overrides for conditional prefix/suffix.
    var fieldAffixOverrides: [VariableAffixRule]? = nil
    /// Whether conditional prefixes/suffixes apply to this field (`true` for Description & Extended Description).
    var applyAffixes: Bool = true
    /// Snapshot of normalized person name / synonym → title from Structured Person Shown.
    var personTitles: [String: String] = [:]
    /// List variable separator preferences from Settings.
    var listSeparators: VariableListSeparatorSettings = .default
    /// Optional template name recorded on newly resolved spans for tooltip context.
    var templateName: String? = nil
    /// Reference timestamp for `{date}` and `span.resolvedAt`.
    var now: Date = Date()
    /// When false (default during re-process), point-in-time tokens (`{date}`, `{seq}`) keep their
    /// original resolved values instead of jumping to today's date or a new batch index.
    var recomputePointInTimeTokens: Bool = false
}

/// Single-pass left-to-right variable resolver that produces clean plain text alongside exact
/// UTF-16 `VariableProvenanceSpan` metadata, supports conditional non-empty prefix/suffix rules,
/// re-processes tracked spans in place without touching manual edits, and evaluates live staleness.
nonisolated struct VariableSpanResolver: Sendable {
    private static let voiceMemoTranscriptToken = "{voiceMemoTranscript}"

    /// Matches every supported variable token in one pass.
    private static func makeTokenPattern() -> Regex<(Substring, Substring?)> {
        /(?:\{(date|date:[^{}]+|dateCreated|dateCreated:[^{}]+|dateCaptured|dateCaptured:[^{}]+|filename|initials|persons:titleFirst|persons:titleAfter|persons:title|persons|keywords|voiceMemoTranscript|number|team1|team2|match|teamCategory|teamCategory:[A-Za-z]{2,3}(?:[-_][A-Za-z]{2,4})?|event|eventVenue|guestRole|guestAffiliation|gps|gps:city|gps:country|latitude|longitude|field:[^{}]+|seq|seq:\d+)\}|\(number\))/
    }

    private let interpolator = PresetVariableInterpolator()

    /// Resolves all variable tokens in `template` left-to-right, returning clean plain text and
    /// exact UTF-16 provenance spans (including zero-length spans for empty variables).
    func resolveTemplate(
        _ template: String,
        context: VariableSpanResolutionContext
    ) -> (text: String, provenance: FieldVariableProvenance) {
        var output = ""
        var spans: [VariableProvenanceSpan] = []
        var cursor = template.startIndex

        for match in template.matches(of: Self.makeTokenPattern()) {
            if cursor < match.range.lowerBound {
                output.append(contentsOf: template[cursor..<match.range.lowerBound])
            }
            let token = String(template[match.range])
            let resolved = resolveToken(token, context: context)
            if resolved.keepLiteral {
                output.append(token)
            } else {
                let affix = context.applyAffixes
                    ? VariableAffixSettingsStore.effectiveAffixes(
                        for: token,
                        overrides: context.fieldAffixOverrides,
                        globalRules: context.globalAffixes
                    )
                    : (prefix: "", suffix: "", isCustom: false)
                let rendered = resolved.value.isEmpty ? "" : "\(affix.prefix)\(resolved.value)\(affix.suffix)"
                let startUTF16 = (output as NSString).length
                let lengthUTF16 = (rendered as NSString).length
                output.append(rendered)
                spans.append(
                    VariableProvenanceSpan(
                        location: startUTF16,
                        length: lengthUTF16,
                        variableToken: token,
                        prefix: affix.prefix,
                        suffix: affix.suffix,
                        hasCustomAffixes: affix.isCustom,
                        resolvedValue: resolved.value,
                        renderedText: rendered,
                        sourceCoordinate: resolved.sourceCoordinate,
                        templateName: context.templateName,
                        resolvedAt: context.now
                    )
                )
            }
            cursor = match.range.upperBound
        }

        if cursor < template.endIndex {
            output.append(contentsOf: template[cursor..<template.endIndex])
        }

        return (output, FieldVariableProvenance(lastResolvedText: output, spans: spans))
    }

    /// Re-processes a field's existing tracked spans AND expands any newly typed literal `{variable}`
    /// tokens in surrounding literal segments, leaving manual text outside spans untouched.
    func reprocess(
        text: String,
        provenance: FieldVariableProvenance?,
        context: VariableSpanResolutionContext
    ) -> (text: String, provenance: FieldVariableProvenance) {
        guard let aligned = provenance?.normalized(forAuthoritativeText: text),
              !aligned.spans.isEmpty else {
            return resolveTemplate(text, context: context)
        }

        let nsText = text as NSString
        var output = ""
        var newSpans: [VariableProvenanceSpan] = []
        var cursorUTF16 = 0

        for span in aligned.spans {
            if cursorUTF16 < span.location {
                let literalSegment = nsText.substring(with: NSRange(location: cursorUTF16, length: span.location - cursorUTF16))
                let segmentResult = resolveTemplate(literalSegment, context: context)
                let baseOffset = (output as NSString).length
                output.append(segmentResult.text)
                for var segSpan in segmentResult.provenance.spans {
                    segSpan.location += baseOffset
                    newSpans.append(segSpan)
                }
            }

            let updatedSpan = reevaluateSpan(span, atUTF16Offset: (output as NSString).length, context: context)
            output.append(updatedSpan.renderedText)
            newSpans.append(updatedSpan)
            cursorUTF16 = span.endLocation
        }

        if cursorUTF16 < nsText.length {
            let tailSegment = nsText.substring(with: NSRange(location: cursorUTF16, length: nsText.length - cursorUTF16))
            let tailResult = resolveTemplate(tailSegment, context: context)
            let baseOffset = (output as NSString).length
            output.append(tailResult.text)
            for var segSpan in tailResult.provenance.spans {
                segSpan.location += baseOffset
                newSpans.append(segSpan)
            }
        }

        return (output, FieldVariableProvenance(lastResolvedText: output, spans: newSpans))
    }

    /// Re-evaluates and splices a single tracked span in `text`, shifting subsequent spans cleanly.
    func reprocessSingleSpan(
        id spanID: UUID,
        in text: String,
        provenance: FieldVariableProvenance,
        context: VariableSpanResolutionContext
    ) -> (text: String, provenance: FieldVariableProvenance)? {
        guard provenance.isValid(for: text),
              let index = provenance.spans.firstIndex(where: { $0.id == spanID }) else {
            return nil
        }

        let target = provenance.spans[index]
        let updated = reevaluateSpan(target, atUTF16Offset: target.location, context: context)
        let nsText = text as NSString
        let newText = nsText.replacingCharacters(in: target.range, with: updated.renderedText)
        let delta = updated.length - target.length

        var spans = provenance.spans
        spans[index] = updated
        if delta != 0 {
            for i in (index + 1)..<spans.count {
                spans[i].location += delta
            }
        }
        return (newText, FieldVariableProvenance(lastResolvedText: newText, spans: spans))
    }

    /// Evaluates whether one tracked span is fresh or stale against current metadata/context.
    /// Synchronous and network-free — safe to call live on `@MainActor`.
    func evaluateStaleness(
        for span: VariableProvenanceSpan,
        context: VariableSpanResolutionContext
    ) -> VariableSpanStaleness {
        let token = span.variableToken

        // Point-in-time tokens do not go stale automatically just because time passed or selection changed.
        if Self.isPointInTimeToken(token) {
            return .fresh
        }

        let affix = effectiveAffixForExistingSpan(span, context: context)

        // Reverse-geocoded place tokens use coordinate snapshots so staleness never triggers network calls.
        if token == "{gps:city}" || token == "{gps:country}" {
            let currentCoord: VariableProvenanceCoordinate? = {
                guard let lat = context.existingMetadata?.latitude,
                      let lon = context.existingMetadata?.longitude else { return nil }
                return VariableProvenanceCoordinate(latitude: lat, longitude: lon)
            }()
            if let currentCoord {
                if !currentCoord.matches(span.sourceCoordinate) {
                    return .staleNeedsAsyncLookup
                }
                // Same coordinates: check if conditional affixes changed for a non-empty value.
                let newRendered = span.resolvedValue.isEmpty ? "" : "\(affix.prefix)\(span.resolvedValue)\(affix.suffix)"
                if !renderedMatchesExistingSpan(newRawValue: span.resolvedValue, newRendered: newRendered, span: span, affix: affix) {
                    return .stale(newRawValue: span.resolvedValue, newRenderedText: newRendered)
                }
                return .fresh
            } else {
                // Coordinates removed or absent.
                if span.resolvedValue.isEmpty && span.renderedText.isEmpty {
                    return .fresh
                }
                return .stale(newRawValue: "", newRenderedText: "")
            }
        }

        // Sports number requires async roster/face lookup unless caller supplied `context.sportsNumber`.
        if token == "(number)" || token == "{number}" {
            guard let sportsNumber = context.sportsNumber else {
                let newRendered = span.resolvedValue.isEmpty ? "" : "\(affix.prefix)\(span.resolvedValue)\(affix.suffix)"
                if !renderedMatchesExistingSpan(newRawValue: span.resolvedValue, newRendered: newRendered, span: span, affix: affix) {
                    return .stale(newRawValue: span.resolvedValue, newRenderedText: newRendered)
                }
                return .fresh
            }
            let newRendered = sportsNumber.isEmpty ? "" : "\(affix.prefix)\(sportsNumber)\(affix.suffix)"
            return renderedMatchesExistingSpan(newRawValue: sportsNumber, newRendered: newRendered, span: span, affix: affix)
                ? .fresh
                : .stale(newRawValue: sportsNumber, newRenderedText: newRendered)
        }

        // Match variables need the folder's match setup; without it a span keeps its value.
        if SportsMatchVariables.isMatchToken(token) {
            let value = context.sportsMatch?.value(for: token) ?? span.resolvedValue
            let newRendered = value.isEmpty ? "" : "\(affix.prefix)\(value)\(affix.suffix)"
            return renderedMatchesExistingSpan(newRawValue: value, newRendered: newRendered, span: span, affix: affix)
                ? .fresh
                : .stale(newRawValue: value, newRenderedText: newRendered)
        }

        var syncContext = context
        syncContext.replaceMissingVoiceMemoTranscriptWithEmpty = true
        let resolved = resolveToken(token, context: syncContext)
        guard !resolved.keepLiteral else { return .fresh }

        let newRendered = resolved.value.isEmpty ? "" : "\(affix.prefix)\(resolved.value)\(affix.suffix)"
        if renderedMatchesExistingSpan(newRawValue: resolved.value, newRendered: newRendered, span: span, affix: affix) {
            return .fresh
        }
        return .stale(newRawValue: resolved.value, newRenderedText: newRendered)
    }

    /// Compares a freshly evaluated rendered span against a persisted span, tolerating outer
    /// whitespace trimmed at a field boundary by EXIF/XMP serializers (e.g. trailing `", "`
    /// trimmed to `","`) when the underlying raw value and effective affixes are unchanged.
    private func renderedMatchesExistingSpan(
        newRawValue: String,
        newRendered: String,
        span: VariableProvenanceSpan,
        affix: (prefix: String, suffix: String, isCustom: Bool)
    ) -> Bool {
        if newRendered == span.renderedText {
            return true
        }
        guard newRawValue == span.resolvedValue,
              affix.prefix == span.prefix,
              affix.suffix == span.suffix else {
            return false
        }
        return newRendered.trimmingCharacters(in: .whitespaces)
            == span.renderedText.trimmingCharacters(in: .whitespaces)
    }

    static func isPointInTimeToken(_ token: String) -> Bool {
        token == "{date}"
            || token.hasPrefix("{date:")
            || token == "{seq}"
            || token.hasPrefix("{seq:")
    }

    static func containsGPSPlaceToken(in text: String?, provenance: FieldVariableProvenance?) -> Bool {
        if let text, text.contains("{gps:city}") || text.contains("{gps:country}") {
            return true
        }
        if let provenance, provenance.spans.contains(where: {
            $0.variableToken == "{gps:city}" || $0.variableToken == "{gps:country}"
        }) {
            return true
        }
        return false
    }

    static func containsSportsNumberToken(in text: String?, provenance: FieldVariableProvenance?) -> Bool {
        if let text, text.contains("(number)") || text.contains("{number}") {
            return true
        }
        if let provenance, provenance.spans.contains(where: {
            $0.variableToken == "(number)" || $0.variableToken == "{number}"
        }) {
            return true
        }
        return false
    }

    static func containsSportsMatchToken(in text: String?, provenance: FieldVariableProvenance?) -> Bool {
        SportsMatchVariables.containsToken(in: text) || provenance?.containsSportsMatchSpan == true
    }

    static func containsVoiceMemoTranscriptToken(in text: String?, provenance: FieldVariableProvenance?) -> Bool {
        if let text, text.contains(Self.voiceMemoTranscriptToken) {
            return true
        }
        if let provenance, provenance.spans.contains(where: {
            $0.variableToken == Self.voiceMemoTranscriptToken
        }) {
            return true
        }
        return false
    }

    // MARK: - Private Helpers

    private func effectiveAffixForExistingSpan(
        _ span: VariableProvenanceSpan,
        context: VariableSpanResolutionContext
    ) -> (prefix: String, suffix: String, isCustom: Bool) {
        guard context.applyAffixes else { return ("", "", false) }
        if span.hasCustomAffixes {
            return (span.prefix, span.suffix, true)
        }
        return VariableAffixSettingsStore.effectiveAffixes(
            for: span.variableToken,
            overrides: context.fieldAffixOverrides,
            globalRules: context.globalAffixes
        )
    }

    private func reevaluateSpan(
        _ span: VariableProvenanceSpan,
        atUTF16Offset offset: Int,
        context: VariableSpanResolutionContext
    ) -> VariableProvenanceSpan {
        let affix = effectiveAffixForExistingSpan(span, context: context)

        if Self.isPointInTimeToken(span.variableToken), !context.recomputePointInTimeTokens {
            let rendered = span.resolvedValue.isEmpty ? "" : "\(affix.prefix)\(span.resolvedValue)\(affix.suffix)"
            return VariableProvenanceSpan(
                id: span.id,
                location: offset,
                length: (rendered as NSString).length,
                variableToken: span.variableToken,
                prefix: affix.prefix,
                suffix: affix.suffix,
                hasCustomAffixes: affix.isCustom,
                resolvedValue: span.resolvedValue,
                renderedText: rendered,
                sourceCoordinate: span.sourceCoordinate,
                templateName: span.templateName,
                resolvedAt: span.resolvedAt
            )
        }

        let resolved = resolveToken(span.variableToken, context: context)
        if resolved.keepLiteral {
            // Async lookup failed (e.g. offline/network error during reverse-geocode): retain existing span text.
            return VariableProvenanceSpan(
                id: span.id,
                location: offset,
                length: (span.renderedText as NSString).length,
                variableToken: span.variableToken,
                prefix: span.prefix,
                suffix: span.suffix,
                hasCustomAffixes: span.hasCustomAffixes,
                resolvedValue: span.resolvedValue,
                renderedText: span.renderedText,
                sourceCoordinate: span.sourceCoordinate,
                templateName: span.templateName,
                resolvedAt: span.resolvedAt
            )
        }

        let rendered = resolved.value.isEmpty ? "" : "\(affix.prefix)\(resolved.value)\(affix.suffix)"
        return VariableProvenanceSpan(
            id: span.id,
            location: offset,
            length: (rendered as NSString).length,
            variableToken: span.variableToken,
            prefix: affix.prefix,
            suffix: affix.suffix,
            hasCustomAffixes: affix.isCustom,
            resolvedValue: resolved.value,
            renderedText: rendered,
            sourceCoordinate: resolved.sourceCoordinate,
            templateName: span.templateName,
            resolvedAt: context.now
        )
    }

    private struct TokenResolution {
        let value: String
        let keepLiteral: Bool
        let sourceCoordinate: VariableProvenanceCoordinate?
    }

    private func resolveToken(
        _ token: String,
        context: VariableSpanResolutionContext
    ) -> TokenResolution {
        if token == "{date}" {
            return TokenResolution(
                value: POSIXDateFormatters.formatMediumDate(context.now),
                keepLiteral: false,
                sourceCoordinate: nil
            )
        }

        if token.hasPrefix("{date:"), token.hasSuffix("}") {
            let start = token.index(token.startIndex, offsetBy: 6)
            let end = token.index(before: token.endIndex)
            let format = String(token[start..<end])
            let canonical: String = switch format.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
            case "YYYYMMDD": "yyyyMMdd"
            case "DDMMYYYY": "ddMMyyyy"
            case "YYYY-MM-DD": "yyyy-MM-dd"
            case "DD-MM-YYYY": "dd-MM-yyyy"
            default: format
            }
            return TokenResolution(
                value: POSIXDateFormatters.format(context.now, dateFormat: canonical),
                keepLiteral: false,
                sourceCoordinate: nil
            )
        }

        if token == "{gps:city}" || token == "{gps:country}" {
            guard let lat = context.existingMetadata?.latitude,
                  let lon = context.existingMetadata?.longitude else {
                return TokenResolution(value: "", keepLiteral: false, sourceCoordinate: nil)
            }
            guard let place = context.gpsPlace else {
                return TokenResolution(value: "", keepLiteral: true, sourceCoordinate: nil)
            }
            let value = token == "{gps:city}" ? place.city : place.country
            return TokenResolution(
                value: value,
                keepLiteral: false,
                sourceCoordinate: VariableProvenanceCoordinate(latitude: lat, longitude: lon)
            )
        }

        if token == "(number)" || token == "{number}" {
            return TokenResolution(
                value: context.sportsNumber ?? "",
                keepLiteral: false,
                sourceCoordinate: nil
            )
        }

        if SportsMatchVariables.isMatchToken(token) {
            guard let match = context.sportsMatch else {
                // Not looked up (live editor paths): keep the token rather than writing "".
                return TokenResolution(value: "", keepLiteral: true, sourceCoordinate: nil)
            }
            return TokenResolution(value: match.value(for: token) ?? "", keepLiteral: false, sourceCoordinate: nil)
        }

        if token == Self.voiceMemoTranscriptToken {
            if let transcript = context.voiceMemoTranscriptContext {
                return TokenResolution(value: transcript.reviewedText, keepLiteral: false, sourceCoordinate: nil)
            } else if context.replaceMissingVoiceMemoTranscriptWithEmpty {
                return TokenResolution(value: "", keepLiteral: false, sourceCoordinate: nil)
            } else {
                return TokenResolution(value: "", keepLiteral: true, sourceCoordinate: nil)
            }
        }

        // Delegate all standard synchronous tokens (`{date}`, `{date:…}`, `{dateCreated}`, `{dateCaptured}`,
        // `{filename}`, `{initials}`, `{persons}`, `{keywords}`, `{gps}`, `{latitude}`, `{longitude}`,
        // `{seq}`, `{seq:N}`, `{field:…}`) to `PresetVariableInterpolator` so formatting, aliases,
        // recursion budgets, and byte caps remain 100% consistent with existing behavior.
        let value = interpolator.resolve(
            token,
            filename: context.filename,
            existingMetadata: context.existingMetadata,
            sequenceIndex: context.sequenceIndex,
            initials: context.initials,
            voiceMemoTranscriptContext: context.voiceMemoTranscriptContext,
            replaceMissingVoiceMemoTranscriptWithEmpty: context.replaceMissingVoiceMemoTranscriptWithEmpty,
            personTitles: context.personTitles,
            listSeparators: context.listSeparators
        )
        return TokenResolution(value: value, keepLiteral: false, sourceCoordinate: nil)
    }
}
