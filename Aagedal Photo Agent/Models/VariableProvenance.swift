import Foundation

/// A conditional non-empty prefix and/or suffix attached to a metadata variable token.
/// Affixes are emitted ONLY when the variable resolves to a non-empty value, and apply to
/// prose fields (`Description` and `Extended Description`).
nonisolated struct VariableAffixRule: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: UUID
    var variableToken: String
    var prefix: String
    var suffix: String
    var isEnabled: Bool

    init(
        id: UUID = UUID(),
        variableToken: String,
        prefix: String = "",
        suffix: String = "",
        isEnabled: Bool = true
    ) {
        self.id = id
        self.variableToken = variableToken
        self.prefix = prefix
        self.suffix = suffix
        self.isEnabled = isEnabled
    }

    /// Normalizes a variable token so case/formatting variants (e.g. `{field:City}` vs `{field:city}`,
    /// `{number}` vs `(number)`) resolve to the same affix rule.
    static func canonicalToken(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "{number}" || trimmed == "(number)" {
            return "(number)"
        }
        if trimmed.hasPrefix("{field:"), trimmed.hasSuffix("}") {
            let start = trimmed.index(trimmed.startIndex, offsetBy: 7)
            let end = trimmed.index(before: trimmed.endIndex)
            let name = String(trimmed[start..<end])
                .lowercased()
                .replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "-", with: "")
                .replacingOccurrences(of: "_", with: "")
            return "{field:\(name)}"
        }
        return trimmed
    }

    var canonicalToken: String {
        Self.canonicalToken(variableToken)
    }

    var hasAnyAffix: Bool {
        !prefix.isEmpty || !suffix.isEmpty
    }
}

/// Snapshot of GPS coordinates at the time `{gps:city}` / `{gps:country}` was resolved so
/// staleness can be detected instantly without issuing network geocode requests.
nonisolated struct VariableProvenanceCoordinate: Codable, Equatable, Hashable, Sendable {
    var latitude: Double
    var longitude: Double

    func matches(_ other: VariableProvenanceCoordinate?, tolerance: Double = 1e-6) -> Bool {
        guard let other else { return false }
        return abs(latitude - other.latitude) <= tolerance
            && abs(longitude - other.longitude) <= tolerance
    }
}

/// Tracks one resolved variable occurrence inside a prose field (`Description` or `Extended Description`).
/// Offsets are UTF-16 code units matching `NSRange` / `NSString` / `NSTextView`.
nonisolated struct VariableProvenanceSpan: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: UUID
    /// UTF-16 start offset in the field's clean text.
    var location: Int
    /// UTF-16 length in the field's clean text. `0` represents a display-only empty variable anchor.
    var length: Int
    /// Variable token that produced this span, e.g. `"{persons}"`, `"{field:city}"`, `"(number)"`.
    var variableToken: String
    /// Conditional prefix applied when `resolvedValue` is non-empty.
    var prefix: String
    /// Conditional suffix applied when `resolvedValue` is non-empty.
    var suffix: String
    /// True when prefix/suffix came from a per-template/field override rather than global Settings.
    var hasCustomAffixes: Bool
    /// Raw variable value before conditional prefix/suffix.
    var resolvedValue: String
    /// Exact text written into `location ..< (location + length)` (`""` when empty).
    var renderedText: String
    /// GPS coordinate snapshot for reverse-geocoded place tokens.
    var sourceCoordinate: VariableProvenanceCoordinate?
    /// Optional name of the template that inserted this variable.
    var templateName: String?
    /// When this span was last resolved.
    var resolvedAt: Date

    init(
        id: UUID = UUID(),
        location: Int,
        length: Int,
        variableToken: String,
        prefix: String = "",
        suffix: String = "",
        hasCustomAffixes: Bool = false,
        resolvedValue: String,
        renderedText: String,
        sourceCoordinate: VariableProvenanceCoordinate? = nil,
        templateName: String? = nil,
        resolvedAt: Date = Date()
    ) {
        self.id = id
        self.location = location
        self.length = length
        self.variableToken = variableToken
        self.prefix = prefix
        self.suffix = suffix
        self.hasCustomAffixes = hasCustomAffixes
        self.resolvedValue = resolvedValue
        self.renderedText = renderedText
        self.sourceCoordinate = sourceCoordinate
        self.templateName = templateName
        // ISO-8601 sidecar encoding stores whole seconds; normalize on creation for lossless round-trip equality.
        self.resolvedAt = Date(timeIntervalSince1970: floor(resolvedAt.timeIntervalSince1970))
    }

    var range: NSRange { NSRange(location: location, length: length) }
    var endLocation: Int { location + length }
    var isEmptyAnchor: Bool { length == 0 }
}

/// Live variable provenance state for one tracked field (`description` or `extendedDescription`).
nonisolated struct FieldVariableProvenance: Codable, Equatable, Sendable {
    /// Exact field text at the time spans were last synchronized. Any mismatch against the
    /// authoritative file/XMP value indicates an external edit (e.g. Photo Mechanic) and
    /// prevents cached provenance from overwriting external text.
    var lastResolvedText: String
    /// Ordered, non-overlapping spans in `lastResolvedText`.
    var spans: [VariableProvenanceSpan]

    init(lastResolvedText: String, spans: [VariableProvenanceSpan]) {
        self.lastResolvedText = lastResolvedText
        self.spans = spans.sorted {
            if $0.location != $1.location { return $0.location < $1.location }
            return $0.length < $1.length
        }
    }

    /// Returns a valid provenance aligned to `currentText`, tolerating leading/trailing whitespace
    /// normalization performed by XMP/EXIF serializers without mistaking it for an external edit.
    /// Returns `nil` if any non-whitespace content differs (genuine external edit).
    func normalized(forAuthoritativeText currentText: String) -> FieldVariableProvenance? {
        if isValid(for: currentText) {
            return self
        }
        let lastNS = lastResolvedText as NSString
        let currentNS = currentText as NSString

        if currentText.isEmpty {
            guard lastResolvedText.allSatisfy(\.isWhitespace) else { return nil }
            let adjusted = spans.compactMap { span -> VariableProvenanceSpan? in
                guard span.isEmptyAnchor || span.renderedText.allSatisfy(\.isWhitespace) else { return nil }
                var copy = span
                copy.location = 0
                copy.length = 0
                copy.renderedText = ""
                return copy
            }
            guard !adjusted.isEmpty else { return nil }
            let result = FieldVariableProvenance(lastResolvedText: "", spans: adjusted)
            return result.isValid(for: "") ? result : nil
        }

        // Check if `currentText` equals `lastResolvedText` modulo stripped leading/trailing whitespace.
        let matchRange = lastNS.range(of: currentText)
        guard matchRange.location != NSNotFound else { return nil }
        let leadingPrefix = lastNS.substring(to: matchRange.location)
        let trailingSuffix = lastNS.substring(from: matchRange.location + matchRange.length)
        guard leadingPrefix.allSatisfy(\.isWhitespace),
              trailingSuffix.allSatisfy(\.isWhitespace) else {
            return nil
        }

        let leadShift = matchRange.location
        let newLen = currentNS.length
        var adjusted: [VariableProvenanceSpan] = []
        adjusted.reserveCapacity(spans.count)

        for var span in spans {
            if span.isEmptyAnchor {
                let shifted = max(0, min(newLen, span.location - leadShift))
                span.location = shifted
                adjusted.append(span)
            } else {
                let rawStart = span.location - leadShift
                let rawEnd = span.endLocation - leadShift
                let clampedStart = max(0, min(newLen, rawStart))
                let clampedEnd = max(clampedStart, min(newLen, rawEnd))
                let trimmedPrefixLen = clampedStart - rawStart
                let trimmedSuffixLen = rawEnd - clampedEnd
                let origRenderedNS = span.renderedText as NSString
                if trimmedPrefixLen > 0 {
                    let cut = origRenderedNS.substring(to: min(trimmedPrefixLen, origRenderedNS.length))
                    guard cut.allSatisfy(\.isWhitespace) else { return nil }
                }
                if trimmedSuffixLen > 0 {
                    let cutStart = max(0, origRenderedNS.length - trimmedSuffixLen)
                    let cut = origRenderedNS.substring(from: cutStart)
                    guard cut.allSatisfy(\.isWhitespace) else { return nil }
                }
                span.location = clampedStart
                span.length = clampedEnd - clampedStart
                span.renderedText = currentNS.substring(with: NSRange(location: span.location, length: span.length))
                adjusted.append(span)
            }
        }

        let candidate = FieldVariableProvenance(lastResolvedText: currentText, spans: adjusted)
        return candidate.isValid(for: currentText) ? candidate : nil
    }

    /// True when `currentText` matches `lastResolvedText` and every span matches its slice in `currentText`.
    func isValid(for currentText: String) -> Bool {
        guard currentText == lastResolvedText else { return false }
        let ns = currentText as NSString
        var previousEnd = 0
        for span in spans {
            guard span.location >= previousEnd,
                  span.length >= 0,
                  span.endLocation <= ns.length else {
                return false
            }
            let slice = ns.substring(with: span.range)
            guard slice == span.renderedText else { return false }
            previousEnd = span.endLocation
        }
        return true
    }

    /// Updates spans for an exact in-app edit (`editRange` replaced by `replacement` in `oldText`,
    /// yielding `newText`):
    /// - Edits strictly outside a span shift its range cleanly.
    /// - Edits touching inside a non-empty span detach that span (manual edits are never overwritten).
    /// - Deleting a span (or deleting across an empty anchor) drops its binding.
    /// - For a pure insertion at an offset holding empty anchors, `emptyAnchorInsertionIndex`
    ///   (0...K) specifies how many co-located empty anchors lie to the *left* of the caret and
    ///   must remain at `editRange.location`, while the remaining anchors shift right.
    mutating func applyEdit(
        in oldText: String,
        range editRange: NSRange,
        replacement: String,
        newText: String,
        emptyAnchorInsertionIndex: Int? = nil
    ) {
        guard isValid(for: oldText) else {
            // Provenance was already out of sync; drop bindings rather than guessing offsets.
            spans = []
            lastResolvedText = newText
            return
        }

        let replacementLength = (replacement as NSString).length
        let delta = replacementLength - editRange.length
        let editStart = editRange.location
        let editEnd = editRange.location + editRange.length
        let isPureInsertion = editRange.length == 0 && replacementLength > 0

        var updated: [VariableProvenanceSpan] = []
        updated.reserveCapacity(spans.count)
        var emptyAnchorIndexAtInsertion = 0

        for var span in spans {
            if span.isEmptyAnchor {
                let anchor = span.location
                if editRange.length > 0 && editStart < anchor && editEnd > anchor {
                    // Selection deleted across the anchor — drop binding.
                    continue
                } else if isPureInsertion && anchor == editStart {
                    let stackIndex = emptyAnchorIndexAtInsertion
                    emptyAnchorIndexAtInsertion += 1
                    if let insertionIndex = emptyAnchorInsertionIndex, stackIndex < insertionIndex {
                        // Caret was explicitly placed *after* this empty anchor — leave it to the left.
                        updated.append(span)
                    } else {
                        span.location = max(0, anchor + delta)
                        updated.append(span)
                    }
                } else if editEnd <= anchor {
                    // Insertion or deletion strictly before (or insertion right at) the anchor shifts it.
                    span.location = max(0, anchor + delta)
                    updated.append(span)
                } else {
                    // Edit strictly after anchor (or anchor sits on the left boundary of a deletion).
                    updated.append(span)
                }
            } else {
                let start = span.location
                let end = span.endLocation
                if editEnd <= start {
                    // Edit strictly before span (including inserting right before its start).
                    span.location = max(0, start + delta)
                    updated.append(span)
                } else if editStart >= end {
                    // Edit strictly after span (including inserting right after its end).
                    updated.append(span)
                } else {
                    // Edit overlaps or deletes part/all of the span — detach/drop binding so
                    // manual text is never overwritten by a future re-process.
                    continue
                }
            }
        }

        let nsNew = newText as NSString
        spans = updated.filter { span in
            span.location >= 0 && span.endLocation <= nsNew.length
                && nsNew.substring(with: span.range) == span.renderedText
        }
        lastResolvedText = newText
    }

    /// Fallback edit tracker when only `oldText` and `newText` are available (derives the minimal
    /// single UTF-16 edit range between them and delegates to `applyEdit`).
    mutating func applyTextChange(from oldText: String, to newText: String) {
        guard oldText != newText else { return }
        let oldNS = oldText as NSString
        let newNS = newText as NSString
        let oldLen = oldNS.length
        let newLen = newNS.length

        var prefixLen = 0
        let minLen = min(oldLen, newLen)
        while prefixLen < minLen, oldNS.character(at: prefixLen) == newNS.character(at: prefixLen) {
            prefixLen += 1
        }
        if prefixLen > 0 {
            if (prefixLen < oldLen && UTF16.isTrailSurrogate(oldNS.character(at: prefixLen)))
                || (prefixLen < newLen && UTF16.isTrailSurrogate(newNS.character(at: prefixLen))) {
                prefixLen -= 1
            }
        }

        var suffixLen = 0
        let maxSuffix = minLen - prefixLen
        while suffixLen < maxSuffix,
              oldNS.character(at: oldLen - 1 - suffixLen) == newNS.character(at: newLen - 1 - suffixLen) {
            suffixLen += 1
        }
        if suffixLen > 0 {
            let oldSuffixStart = oldLen - suffixLen
            let newSuffixStart = newLen - suffixLen
            if (oldSuffixStart < oldLen && UTF16.isTrailSurrogate(oldNS.character(at: oldSuffixStart)))
                || (newSuffixStart < newLen && UTF16.isTrailSurrogate(newNS.character(at: newSuffixStart))) {
                suffixLen -= 1
            }
        }

        let editRange = NSRange(location: prefixLen, length: oldLen - prefixLen - suffixLen)
        let replacement = newNS.substring(with: NSRange(location: prefixLen, length: newLen - prefixLen - suffixLen))
        applyEdit(in: oldText, range: editRange, replacement: replacement, newText: newText)
    }

    mutating func detachSpan(id: UUID) {
        spans.removeAll { $0.id == id }
    }

    /// Relocates an empty variable anchor to `targetLocation` (clamped inside `currentText` and
    /// snapped out of the interior of any non-empty tracked span so spans never overlap).
    /// Returns `true` when the anchor moved or changed order among co-located anchors.
    @discardableResult
    mutating func moveEmptyAnchor(
        id: UUID,
        toLocation rawTargetLocation: Int,
        in currentText: String
    ) -> Bool {
        guard isValid(for: currentText),
              let existingIndex = spans.firstIndex(where: { $0.id == id }),
              spans[existingIndex].isEmptyAnchor else {
            return false
        }

        let maxOffset = (currentText as NSString).length
        var target = max(0, min(maxOffset, rawTargetLocation))

        // Never place an empty anchor strictly inside a non-empty span; snap to its closer boundary.
        for span in spans where span.id != id && !span.isEmptyAnchor {
            if span.location < target && target < span.endLocation {
                let distToStart = target - span.location
                let distToEnd = span.endLocation - target
                target = distToStart <= distToEnd ? span.location : span.endLocation
                break
            }
        }

        guard spans[existingIndex].location != target else { return false }

        var moving = spans.remove(at: existingIndex)
        moving.location = target

        // Insert after any spans strictly before `target` (and after existing empty anchors already
        // at `target`, before any non-empty span starting at `target`).
        let insertIndex = spans.firstIndex { span in
            if span.location != target { return span.location > target }
            return !span.isEmptyAnchor
        } ?? spans.endIndex
        spans.insert(moving, at: insertIndex)
        return true
    }

    /// Swaps an empty anchor's relative order with the previous or next co-located empty anchor
    /// (at the same UTF-16 offset), or nudges it by one UTF-16 code unit when no co-located
    /// neighbour exists in that direction.
    @discardableResult
    mutating func nudgeEmptyAnchor(
        id: UUID,
        direction: Int,
        in currentText: String
    ) -> Bool {
        guard direction != 0,
              isValid(for: currentText),
              let idx = spans.firstIndex(where: { $0.id == id }),
              spans[idx].isEmptyAnchor else {
            return false
        }
        let step = direction < 0 ? -1 : 1
        let neighborIdx = idx + step
        if spans.indices.contains(neighborIdx),
           spans[neighborIdx].isEmptyAnchor,
           spans[neighborIdx].location == spans[idx].location {
            spans.swapAt(idx, neighborIdx)
            return true
        }
        let ns = currentText as NSString
        let currentLoc = spans[idx].location
        if step < 0 {
            guard currentLoc > 0 else { return false }
            let composed = ns.rangeOfComposedCharacterSequence(at: currentLoc - 1)
            return moveEmptyAnchor(id: id, toLocation: composed.location, in: currentText)
        } else {
            guard currentLoc < ns.length else { return false }
            let composed = ns.rangeOfComposedCharacterSequence(at: currentLoc)
            return moveEmptyAnchor(id: id, toLocation: composed.location + composed.length, in: currentText)
        }
    }
}

/// Snapshot retained in sidecar history when a tracked field is overwritten externally or replaced,
/// preserving the previous text and its variable anchors for inspection/recovery.
nonisolated struct VariableProvenanceHistoryEntry: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var timestamp: Date
    var reason: String
    var fieldKey: String
    var previousText: String
    var previousProvenance: FieldVariableProvenance

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        reason: String,
        fieldKey: String,
        previousText: String,
        previousProvenance: FieldVariableProvenance
    ) {
        self.id = id
        self.timestamp = Date(timeIntervalSince1970: floor(timestamp.timeIntervalSince1970))
        self.reason = reason
        self.fieldKey = fieldKey
        self.previousText = previousText
        self.previousProvenance = previousProvenance
    }
}

extension VariableProvenanceHistoryEntry {
    /// `reason` is persisted English data in the sidecar; translate the known reasons for display.
    nonisolated var localizedReason: String {
        switch reason {
        case "External edit detected": String(localized: "External edit detected")
        case "Replaced by batch edit": String(localized: "Replaced by batch edit")
        case "Template appended": String(localized: "Template appended")
        case "Template applied": String(localized: "Template applied")
        case "Before restoring earlier variable state": String(localized: "Before restoring earlier variable state")
        default: reason
        }
    }
}

/// App-sidecar container for tracked variable provenance on one photo.
/// Stored ONLY in `.photo_metadata/<filename>.meta.json` — never written to embedded IPTC or `.xmp`.
nonisolated struct MetadataVariableProvenance: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let historySnapshotLimit = 20

    /// Prose fields that receive conditional non-empty prefixes and suffixes.
    static let affixFieldKeys: Set<String> = [
        MetadataFieldID.description.rawValue,
        MetadataFieldID.extendedDescription.rawValue,
    ]

    /// All scalar text fields that track variable provenance across template apply and re-process
    /// (including location fields like City/Country/Sublocation so GPS changes cascade into Description).
    static let trackedFieldKeys: Set<String> = [
        MetadataFieldID.headline.rawValue,
        MetadataFieldID.description.rawValue,
        MetadataFieldID.extendedDescription.rawValue,
        MetadataFieldID.creatorJobTitle.rawValue,
        MetadataFieldID.descriptionWriter.rawValue,
        MetadataFieldID.credit.rawValue,
        MetadataFieldID.copyright.rawValue,
        MetadataFieldID.rightsUsageTerms.rawValue,
        MetadataFieldID.webStatementOfRights.rawValue,
        MetadataFieldID.digitalImageGUID.rawValue,
        MetadataFieldID.imageSupplierImageID.rawValue,
        MetadataFieldID.jobId.rawValue,
        MetadataFieldID.dateCreated.rawValue,
        MetadataFieldID.city.rawValue,
        MetadataFieldID.sublocation.rawValue,
        MetadataFieldID.provinceState.rawValue,
        MetadataFieldID.country.rawValue,
        MetadataFieldID.event.rawValue,
        MetadataFieldID.instructions.rawValue,
        MetadataFieldID.source.rawValue,
    ]

    /// Non-prose tracked fields resolved BEFORE Description / Extended Description so
    /// `{field:city}`, `{field:country}`, `{field:sublocation}`, etc. always see freshly updated values.
    /// Source fields (date, location, event, jobId) are ordered before `headline` so a Headline
    /// referencing `{field:city}` or `{field:event}` sees their freshly resolved values too.
    static let nonProseTrackedFieldKeys: [String] = [
        MetadataFieldID.dateCreated.rawValue,
        MetadataFieldID.city.rawValue,
        MetadataFieldID.sublocation.rawValue,
        MetadataFieldID.provinceState.rawValue,
        MetadataFieldID.country.rawValue,
        MetadataFieldID.event.rawValue,
        MetadataFieldID.jobId.rawValue,
        MetadataFieldID.creatorJobTitle.rawValue,
        MetadataFieldID.descriptionWriter.rawValue,
        MetadataFieldID.credit.rawValue,
        MetadataFieldID.copyright.rawValue,
        MetadataFieldID.rightsUsageTerms.rawValue,
        MetadataFieldID.webStatementOfRights.rawValue,
        MetadataFieldID.digitalImageGUID.rawValue,
        MetadataFieldID.imageSupplierImageID.rawValue,
        MetadataFieldID.instructions.rawValue,
        MetadataFieldID.source.rawValue,
        MetadataFieldID.headline.rawValue,
    ]

    var schemaVersion: Int
    /// Live provenance keyed by `MetadataFieldID.rawValue` (`"description"`, `"extendedDescription"`).
    var fields: [String: FieldVariableProvenance]
    /// Historical provenance snapshots preserved when an external edit or replacement supersedes live spans.
    var historySnapshots: [VariableProvenanceHistoryEntry]

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        fields: [String: FieldVariableProvenance] = [:],
        historySnapshots: [VariableProvenanceHistoryEntry] = []
    ) {
        self.schemaVersion = schemaVersion
        self.fields = fields.filter { !$0.value.spans.isEmpty }
        self.historySnapshots = Array(historySnapshots.suffix(Self.historySnapshotLimit))
    }

    var isEmpty: Bool {
        fields.values.allSatisfy { $0.spans.isEmpty } && historySnapshots.isEmpty
    }

    var hasAnyLiveSpans: Bool {
        fields.values.contains { !$0.spans.isEmpty }
    }

    func fieldProvenance(for fieldKey: String) -> FieldVariableProvenance? {
        guard let prov = fields[fieldKey], !prov.spans.isEmpty else { return nil }
        return prov
    }

    mutating func setFieldProvenance(_ provenance: FieldVariableProvenance?, for fieldKey: String) {
        if let provenance, !provenance.spans.isEmpty {
            fields[fieldKey] = provenance
        } else {
            fields.removeValue(forKey: fieldKey)
        }
    }

    mutating func archiveSnapshot(
        fieldKey: String,
        previousText: String,
        previousProvenance: FieldVariableProvenance,
        reason: String,
        timestamp: Date = Date()
    ) {
        guard !previousProvenance.spans.isEmpty else { return }
        historySnapshots.append(
            VariableProvenanceHistoryEntry(
                timestamp: timestamp,
                reason: reason,
                fieldKey: fieldKey,
                previousText: previousText,
                previousProvenance: previousProvenance
            )
        )
        if historySnapshots.count > Self.historySnapshotLimit {
            historySnapshots.removeFirst(historySnapshots.count - Self.historySnapshotLimit)
        }
    }

    /// Reconciles cached provenance against the authoritative metadata text loaded from file/XMP.
    /// External edits always win: any field whose text differs from `lastResolvedText` has its
    /// previous state + anchors archived into `historySnapshots` and its live anchors cleared.
    func reconciling(
        with metadata: IPTCMetadata,
        timestamp: Date = Date()
    ) -> (reconciled: MetadataVariableProvenance, externallyModifiedFields: [String]) {
        var copy = self
        var modified: [String] = []

        for (fieldKey, fieldProv) in fields {
            let authoritativeText = Self.fieldText(for: fieldKey, in: metadata)
            if let aligned = fieldProv.normalized(forAuthoritativeText: authoritativeText) {
                copy.fields[fieldKey] = aligned
            } else {
                copy.archiveSnapshot(
                    fieldKey: fieldKey,
                    previousText: fieldProv.lastResolvedText,
                    previousProvenance: fieldProv,
                    reason: "External edit detected",
                    timestamp: timestamp
                )
                copy.fields.removeValue(forKey: fieldKey)
                modified.append(fieldKey)
            }
        }
        return (copy, modified.sorted())
    }

    /// Extracts the current plain text for a tracked scalar field key.
    static func fieldText(for fieldKey: String, in metadata: IPTCMetadata) -> String {
        switch fieldKey {
        case MetadataFieldID.headline.rawValue: return metadata.title ?? ""
        case MetadataFieldID.description.rawValue: return metadata.description ?? ""
        case MetadataFieldID.extendedDescription.rawValue: return metadata.extendedDescription ?? ""
        case MetadataFieldID.creatorJobTitle.rawValue: return metadata.creatorJobTitle ?? ""
        case MetadataFieldID.descriptionWriter.rawValue: return metadata.descriptionWriter ?? ""
        case MetadataFieldID.credit.rawValue: return metadata.credit ?? ""
        case MetadataFieldID.copyright.rawValue: return metadata.copyright ?? ""
        case MetadataFieldID.rightsUsageTerms.rawValue: return metadata.rightsUsageTerms ?? ""
        case MetadataFieldID.webStatementOfRights.rawValue: return metadata.webStatementOfRights ?? ""
        case MetadataFieldID.digitalImageGUID.rawValue: return metadata.digitalImageGUID ?? ""
        case MetadataFieldID.imageSupplierImageID.rawValue: return metadata.imageSupplierImageID ?? ""
        case MetadataFieldID.jobId.rawValue: return metadata.jobId ?? ""
        case MetadataFieldID.dateCreated.rawValue: return metadata.dateCreated ?? ""
        case MetadataFieldID.city.rawValue: return metadata.city ?? ""
        case MetadataFieldID.sublocation.rawValue: return metadata.sublocation ?? ""
        case MetadataFieldID.provinceState.rawValue: return metadata.provinceState ?? ""
        case MetadataFieldID.country.rawValue: return metadata.country ?? ""
        case MetadataFieldID.event.rawValue: return metadata.event ?? ""
        case MetadataFieldID.instructions.rawValue: return metadata.instructions ?? ""
        case MetadataFieldID.source.rawValue: return metadata.source ?? ""
        default: return ""
        }
    }

    /// Writes a plain text value (empty string → `nil`) back to a tracked scalar field key.
    static func setFieldText(_ text: String, for fieldKey: String, in metadata: inout IPTCMetadata) {
        let value: String? = text.isEmpty ? nil : text
        switch fieldKey {
        case MetadataFieldID.headline.rawValue: metadata.title = value
        case MetadataFieldID.description.rawValue: metadata.description = value
        case MetadataFieldID.extendedDescription.rawValue: metadata.extendedDescription = value
        case MetadataFieldID.creatorJobTitle.rawValue: metadata.creatorJobTitle = value
        case MetadataFieldID.descriptionWriter.rawValue: metadata.descriptionWriter = value
        case MetadataFieldID.credit.rawValue: metadata.credit = value
        case MetadataFieldID.copyright.rawValue: metadata.copyright = value
        case MetadataFieldID.rightsUsageTerms.rawValue: metadata.rightsUsageTerms = value
        case MetadataFieldID.webStatementOfRights.rawValue: metadata.webStatementOfRights = value
        case MetadataFieldID.digitalImageGUID.rawValue: metadata.digitalImageGUID = value
        case MetadataFieldID.imageSupplierImageID.rawValue: metadata.imageSupplierImageID = value
        case MetadataFieldID.jobId.rawValue: metadata.jobId = value
        case MetadataFieldID.dateCreated.rawValue: metadata.dateCreated = value
        case MetadataFieldID.city.rawValue: metadata.city = value
        case MetadataFieldID.sublocation.rawValue: metadata.sublocation = value
        case MetadataFieldID.provinceState.rawValue: metadata.provinceState = value
        case MetadataFieldID.country.rawValue: metadata.country = value
        case MetadataFieldID.event.rawValue: metadata.event = value
        case MetadataFieldID.instructions.rawValue: metadata.instructions = value
        case MetadataFieldID.source.rawValue: metadata.source = value
        default: break
        }
    }

    /// Maps a `{field:...}` token's target name to a tracked scalar field key, if any.
    static func referencedTrackedFieldKey(for token: String) -> String? {
        let canonical = VariableAffixRule.canonicalToken(token)
        guard canonical.hasPrefix("{field:"), canonical.hasSuffix("}") else { return nil }
        let start = canonical.index(canonical.startIndex, offsetBy: 7)
        let end = canonical.index(before: canonical.endIndex)
        let name = String(canonical[start..<end])
        switch name {
        case "title", "headline": return MetadataFieldID.headline.rawValue
        case "description": return MetadataFieldID.description.rawValue
        case "extendeddescription": return MetadataFieldID.extendedDescription.rawValue
        case "creatorjobtitle", "authorsposition": return MetadataFieldID.creatorJobTitle.rawValue
        case "descriptionwriter", "captionwriter": return MetadataFieldID.descriptionWriter.rawValue
        case "credit": return MetadataFieldID.credit.rawValue
        case "copyright": return MetadataFieldID.copyright.rawValue
        case "rightsusageterms", "usageterms": return MetadataFieldID.rightsUsageTerms.rawValue
        case "webstatementofrights", "webstatement": return MetadataFieldID.webStatementOfRights.rawValue
        case "digitalimageguid", "digimageguid": return MetadataFieldID.digitalImageGUID.rawValue
        case "imagesupplierimageid", "supplierimageid": return MetadataFieldID.imageSupplierImageID.rawValue
        case "jobid": return MetadataFieldID.jobId.rawValue
        case "datecreated": return MetadataFieldID.dateCreated.rawValue
        case "city": return MetadataFieldID.city.rawValue
        case "sublocation", "location": return MetadataFieldID.sublocation.rawValue
        case "provincestate", "state", "province": return MetadataFieldID.provinceState.rawValue
        case "country": return MetadataFieldID.country.rawValue
        case "event": return MetadataFieldID.event.rawValue
        case "instructions": return MetadataFieldID.instructions.rawValue
        case "source": return MetadataFieldID.source.rawValue
        default: return nil
        }
    }

    /// Returns nil when completely empty so sidecars without provenance omit the JSON key cleanly.
    var normalizedForPersistence: MetadataVariableProvenance? {
        let prunedFields = fields.filter { !$0.value.spans.isEmpty }
        guard !prunedFields.isEmpty || !historySnapshots.isEmpty else { return nil }
        return MetadataVariableProvenance(
            schemaVersion: Self.currentSchemaVersion,
            fields: prunedFields,
            historySnapshots: Array(historySnapshots.suffix(Self.historySnapshotLimit))
        )
    }

    /// Merges field-scoped provenance updates onto an existing sidecar's provenance during replay/history merge.
    static func merged(
        existing: MetadataVariableProvenance?,
        incoming: MetadataVariableProvenance?,
        modifiedFieldKeys: Set<String>,
        resultingMetadata: IPTCMetadata? = nil
    ) -> MetadataVariableProvenance? {
        guard existing != nil || incoming != nil else { return nil }
        var result = existing ?? MetadataVariableProvenance()
        if let incoming {
            if modifiedFieldKeys.isEmpty {
                result.fields = incoming.fields
            } else {
                for key in trackedFieldKeys {
                    if modifiedFieldKeys.contains(key) {
                        result.setFieldProvenance(incoming.fields[key], for: key)
                    } else if let incField = incoming.fields[key],
                              let resultingMetadata,
                              incField.isValid(for: fieldText(for: key, in: resultingMetadata)) {
                        // Also adopt newly added empty anchors on an unchanged-text field.
                        result.setFieldProvenance(incField, for: key)
                    }
                }
            }
            var seenIDs = Set(result.historySnapshots.map(\.id))
            for entry in incoming.historySnapshots where seenIDs.insert(entry.id).inserted {
                result.historySnapshots.append(entry)
            }
            result.historySnapshots.sort { $0.timestamp < $1.timestamp }
            if result.historySnapshots.count > historySnapshotLimit {
                result.historySnapshots.removeFirst(result.historySnapshots.count - historySnapshotLimit)
            }
        } else if !modifiedFieldKeys.isEmpty {
            // Incoming has no provenance (e.g. all spans were detached or edited outside a
            // provenance-aware editor). Clear live spans on every modified tracked field so
            // stale anchors don't survive and trigger a false "External edit detected" on reload.
            for key in trackedFieldKeys where modifiedFieldKeys.contains(key) {
                result.setFieldProvenance(nil, for: key)
            }
        }
        return result.normalizedForPersistence
    }
}

/// Freshness of one tracked variable span relative to current photo metadata & transcript state.
nonisolated enum VariableSpanStaleness: Equatable, Sendable {
    case fresh
    case stale(newRawValue: String, newRenderedText: String)
    case staleNeedsAsyncLookup
    case staleUpstreamField

    var isStale: Bool {
        switch self {
        case .fresh: return false
        case .stale, .staleNeedsAsyncLookup, .staleUpstreamField: return true
        }
    }
}
