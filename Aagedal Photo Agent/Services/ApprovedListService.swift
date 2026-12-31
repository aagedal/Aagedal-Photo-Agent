import Foundation
import Observation
import os

private let logger = Logger(subsystem: "com.aagedal.photo-agent", category: "ApprovedListService")

nonisolated enum ApprovedListField: String, CaseIterable, Sendable {
    case keywords
    // v1 ships only .keywords. The enum exists so v2 can add .personShown / .city / etc.
    // without changing the service's public API.

    var displayName: String {
        switch self {
        case .keywords: return String(localized: "Keywords")
        }
    }

    var bookmarkKey: String { "approvedList.\(rawValue).bookmark" }
    var enabledKey: String  { "approvedList.\(rawValue).enabled" }
    var modeKey: String     { "approvedList.\(rawValue).mode" }
    var allowStructuredBypassKey: String { "approvedList.\(rawValue).allowStructuredBypass" }

    // v2 slots — declared but not read in v1.
    var remoteURLKey: String       { "approvedList.\(rawValue).remoteURL" }
    var refreshIntervalKey: String { "approvedList.\(rawValue).refreshInterval" }
    var lastRefreshedKey: String   { "approvedList.\(rawValue).lastRefreshed" }
}

enum ApprovedListMode: String, CaseIterable, Identifiable, Sendable {
    case suggest
    case warn
    case strict

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .suggest: return String(localized: "Suggest only")
        case .warn:    return String(localized: "Warn")
        case .strict:  return String(localized: "Strict — reject")
        }
    }

    var description: String {
        switch self {
        case .suggest:
            return String(localized: "Show suggestions while typing. Any keyword can be added; no warning for non-approved entries.")
        case .warn:
            return String(localized: "Show suggestions and visually flag any keyword that is not in the approved list. Non-approved keywords are still allowed.")
        case .strict:
            return String(localized: "Show suggestions and reject any keyword not in the approved list. Existing non-approved keywords on a photo are flagged but not removed.")
        }
    }
}

struct ApprovedListSuggestion: Hashable, Identifiable {
    enum MatchKind: Hashable { case prefix, substring, prioritized }
    let canonical: String
    let matchKind: MatchKind
    /// Optional short provenance pill (e.g. "Mission", "Roster").
    let badge: String?
    /// True when the suggestion is already used elsewhere (e.g. another face group in the folder)
    /// and should render subtly dimmed below unused prioritized entries.
    let isDimmed: Bool
    var id: String { canonical }

    init(
        canonical: String,
        matchKind: MatchKind,
        badge: String? = nil,
        isDimmed: Bool = false
    ) {
        self.canonical = canonical
        self.matchKind = matchKind
        self.badge = badge
        self.isDimmed = isDimmed
    }
}

enum KeywordValidation: Equatable, Sendable {
    case accept
    case acceptCanonical(String)
    case reject(reason: String)
}

/// Immutable approval rules for one operation. Callers that process values after
/// asynchronous work can retain this value instead of consulting changing UI state.
/// The first spelling in the managed list wins, matching the editor's cache.
struct ApprovedKeywordPolicy: Sendable {
    let enabled: Bool
    let mode: ApprovedListMode
    let allowStructuredBypass: Bool
    let canonicalByNormalized: [String: String]

    init(enabled: Bool, mode: ApprovedListMode, allowStructuredBypass: Bool, entries: [String]) {
        let values = ApprovedKeywordPolicyValues(enabled: enabled, strict: mode == .strict, entries: entries)
        self.init(enabled: enabled, mode: mode, allowStructuredBypass: allowStructuredBypass,
            canonicalByNormalized: values.canonicalByNormalized)
    }

    fileprivate init(enabled: Bool, mode: ApprovedListMode, allowStructuredBypass: Bool,
                     canonicalByNormalized: [String: String]) {
        self.enabled = enabled
        self.mode = mode
        self.allowStructuredBypass = allowStructuredBypass
        self.canonicalByNormalized = canonicalByNormalized
    }

    var isActive: Bool { enabled && !canonicalByNormalized.isEmpty }
    var isStrict: Bool { isActive && mode == .strict }

    func validate(_ value: String, source: KeywordSource = .user) -> KeywordValidation {
        guard isActive else { return .accept }
        if source == .structuredTree, allowStructuredBypass { return .accept }
        let values = ApprovedKeywordPolicyValues(enabled: enabled, strict: mode == .strict,
            canonicalByNormalized: canonicalByNormalized)
        if let canonical = values.canonical(value) { return .acceptCanonical(canonical) }
        return values.allows(value) ? .accept : .reject(reason: String(localized: "Not in approved list"))
    }

    func validateBulk(_ values: [String], source: KeywordSource = .user) -> (accepted: [String], rejected: [String]) {
        let bypass = source == .structuredTree && allowStructuredBypass
        return ApprovedKeywordPolicyValues(enabled: enabled && !bypass, strict: mode == .strict,
            canonicalByNormalized: canonicalByNormalized).validateBulk(values)
    }

    static func normalize(_ value: String) -> String {
        ApprovedKeywordPolicyValues.normalize(value)
    }
}

@Observable
final class ApprovedListService {
    /// Shared instance so SwiftUI views referenced from different `SettingsViewModel`
    /// instances (Settings window, ContentView) see the same parsed list + state.
    /// `KeywordListsStore` is the source of truth on disk; the in-memory cache
    /// is what views observe.
    static let shared = ApprovedListService()

    /// Bumped on any state change (file change, mode change, enable toggle).
    /// Views that need to react read this once to register a dependency.
    private(set) var version: Int = 0

    /// Surfaced to Settings UI when the file backing a list could not be read
    /// or parsed. nil = no error.
    private(set) var loadError: String?

    private struct ParsedList {
        let ordered: [String]
        let lookup: Set<String>
        let canonicalByNormalized: [String: String]
        let sourcePath: String
    }

    @ObservationIgnored private var cache: [ApprovedListField: ParsedList] = [:]
    @ObservationIgnored private let importService: ApprovedListImportService
    @ObservationIgnored private let persistence: KeywordListEditorPersistenceService
    @ObservationIgnored private let store: KeywordListsStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let notificationSourceID = UUID()
    @ObservationIgnored private var sourceImportRequestIDs: [ApprovedListField: UUID] = [:]
    @ObservationIgnored private var cacheLoadRequestIDs: [ApprovedListField: UUID] = [:]
    @ObservationIgnored private var cacheLoadTasks: [
        ApprovedListField: Task<KeywordListEditorLoadResult, Error>
    ] = [:]
    @ObservationIgnored nonisolated(unsafe) private var changeObserver: NSObjectProtocol?

    init(
        importService: ApprovedListImportService = .shared,
        persistence: KeywordListEditorPersistenceService = .shared,
        store: KeywordListsStore = .shared,
        defaults: UserDefaults = AppDefaults.store,
        startInitialLoad: Bool = true,
        observeChanges: Bool = true
    ) {
        self.importService = importService
        self.persistence = persistence
        self.store = store
        self.defaults = defaults
        if observeChanges {
            changeObserver = NotificationCenter.default.addObserver(
                forName: .keywordListChanged,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let committedEntries = note.userInfo?[KeywordListsStore.changedEntriesUserInfo]
                    as? [String]
                let destinationURL = note.userInfo?[KeywordListsStore.changedDestinationURLUserInfo] as? URL
                let sourceID = note.userInfo?[KeywordListsStore.changedSourceIDUserInfo] as? UUID
                guard
                    let key = note.userInfo?[KeywordListsStore.changedKeyUserInfo] as? KeywordListKey,
                    case .approved(let field) = key
                else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    // This owner publishes its own committed snapshot directly. Other owners'
                    // identified commits still invalidate this instance's independent cache.
                    guard sourceID != self.notificationSourceID else { return }
                    if let committedEntries, destinationURL == self.store.currentURL(for: key) {
                        self.cancelCacheLoad(for: field)
                        self.installParsed(
                            committedEntries,
                            sourcePath: self.store.currentURL(for: key).path,
                            for: field
                        )
                        self.loadError = nil
                        self.bumpVersion()
                    } else {
                        await self.reloadFromStore(for: field)
                    }
                }
            }
        }
        if startInitialLoad {
            for field in ApprovedListField.allCases {
                scheduleReloadFromStore(for: field)
            }
        }
    }

    nonisolated deinit {
        if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) }
    }

    // MARK: - Public surface

    func isEnabled(_ field: ApprovedListField) -> Bool {
        defaults.bool(forKey: field.enabledKey)
    }

    func mode(for field: ApprovedListField) -> ApprovedListMode {
        if let raw = defaults.string(forKey: field.modeKey),
           let mode = ApprovedListMode(rawValue: raw) {
            return mode
        }
        return .warn
    }

    /// Whether the structured-tree picker's contributions should bypass approved-list
    /// validation. Default true (matches pre-toggle behaviour).
    func allowStructuredBypass(_ field: ApprovedListField) -> Bool {
        if defaults.object(forKey: field.allowStructuredBypassKey) == nil {
            return true
        }
        return defaults.bool(forKey: field.allowStructuredBypassKey)
    }

    func displayPath(for field: ApprovedListField) -> String? {
        _ = version  // observation dependency
        return cache[field]?.sourcePath
    }

    func entryCount(for field: ApprovedListField) -> Int {
        _ = version
        return cache[field]?.ordered.count ?? 0
    }

    /// Entries in stored order — used by the in-app editor and by export bundles.
    func orderedEntries(for field: ApprovedListField) -> [String] {
        _ = version
        return cache[field]?.ordered ?? []
    }

    func setEnabled(_ enabled: Bool, for field: ApprovedListField) {
        guard MCPKeywordSettingsHistory.set(enabled, forKey: field.enabledKey, defaults: defaults) else { return }
        bumpVersion()
    }

    func setMode(_ mode: ApprovedListMode, for field: ApprovedListField) {
        guard MCPKeywordSettingsHistory.set(mode.rawValue, forKey: field.modeKey, defaults: defaults) else { return }
        bumpVersion()
    }

    func setAllowStructuredBypass(_ enabled: Bool, for field: ApprovedListField) {
        guard MCPKeywordSettingsHistory.set(enabled, forKey: field.allowStructuredBypassKey, defaults: defaults) else { return }
        bumpVersion()
    }

    /// Imports a user-picked file into the managed store. After this the file
    /// content lives in the store; the source URL is no longer referenced.
    func importListURL(_ url: URL, for field: ApprovedListField) async throws {
        cancelCacheLoad(for: field)
        let key = KeywordListKey.approved(field)
        let requestID = UUID()
        sourceImportRequestIDs[field] = requestID
        defer {
            if sourceImportRequestIDs[field] == requestID {
                sourceImportRequestIDs[field] = nil
            }
        }
        let destinationURL = try await store.resolveURL(for: key)
        try Task.checkCancellation()
        guard sourceImportRequestIDs[field] == requestID,
              store.currentURL(for: key) == destinationURL else { return }
        let result = try await importService.importEntries(
            from: url,
            to: destinationURL,
            requestID: requestID
        )
        guard case let .committed(commit) = result,
              commit.requestID == requestID else { return }

        store.recordExternalWrite(
            to: key,
            destinationURL: commit.destinationURL,
            entries: commit.entries,
            sourceID: notificationSourceID
        )
        guard sourceImportRequestIDs[field] == requestID else { return }
        guard store.currentURL(for: key) == commit.destinationURL else {
            await reloadFromStore(for: field)
            return
        }
        installParsed(commit.entries, sourcePath: destinationURL.path, for: field)
        loadError = nil
        bumpVersion()
    }

    /// Invalidates observable publication for an in-flight import. The actor still returns
    /// durable-commit evidence if cancellation arrived during its atomic write, but a view that
    /// has disappeared will not publish stale cache state afterward.
    func cancelImport(for field: ApprovedListField) {
        sourceImportRequestIDs[field] = nil
    }

    /// Writes the given entries to the managed store. Used by the editor UI.
    func saveEntries(_ entries: [String], for field: ApprovedListField) async throws {
        cancelCacheLoad(for: field)
        let key = KeywordListKey.approved(field)
        let requestID = UUID()
        cacheLoadRequestIDs[field] = requestID
        defer {
            if cacheLoadRequestIDs[field] == requestID { cacheLoadRequestIDs[field] = nil }
        }
        let destinationURL = try await store.resolveURL(for: key)
        try Task.checkCancellation()
        guard cacheLoadRequestIDs[field] == requestID,
              store.currentURL(for: key) == destinationURL else { return }
        let result = try await persistence.saveEntries(
            entries,
            to: destinationURL,
            requestID: requestID
        )
        guard case let .committed(commit) = result,
              commit.requestID == requestID else { return }

        store.recordExternalWrite(
            to: key,
            destinationURL: commit.destinationURL,
            entries: commit.entries,
            sourceID: notificationSourceID
        )
        guard cacheLoadRequestIDs[field] == requestID else { return }
        guard store.currentURL(for: key) == commit.destinationURL else {
            await reloadFromStore(for: field)
            return
        }
        installParsed(commit.entries, sourcePath: destinationURL.path, for: field)
        loadError = nil
        bumpVersion()
    }

    func clearList(for field: ApprovedListField) async {
        cancelImport(for: field)
        cancelCacheLoad(for: field)
        let key = KeywordListKey.approved(field)
        let requestID = UUID()
        cacheLoadRequestIDs[field] = requestID

        do {
            let destinationURL = try await store.resolveURL(for: key)
            try Task.checkCancellation()
            guard cacheLoadRequestIDs[field] == requestID,
                  store.currentURL(for: key) == destinationURL else { return }
            let result = try await persistence.deleteQuickList(
                at: destinationURL,
                requestID: requestID
            )
            switch result {
            case .missing, .removed:
                let isCurrent = cacheLoadRequestIDs[field] == requestID
                store.recordExternalDeletion(
                    to: key,
                    sourceID: isCurrent && store.currentURL(for: key) == destinationURL
                        ? notificationSourceID : nil
                )
                guard isCurrent else { return }
                cacheLoadRequestIDs[field] = nil
                guard store.currentURL(for: key) == destinationURL else {
                    await reloadFromStore(for: field)
                    return
                }
                cache.removeValue(forKey: field)
                loadError = nil
                bumpVersion()
            case .cancelledBeforeAccess, .cancelledBeforeCommit:
                if cacheLoadRequestIDs[field] == requestID { cacheLoadRequestIDs[field] = nil }
            }
        } catch {
            guard cacheLoadRequestIDs[field] == requestID else { return }
            cacheLoadRequestIDs[field] = nil
            guard !(error is CancellationError) else { return }
            loadError = error.localizedDescription
            bumpVersion()
        }
    }

    /// True if a list is loaded with at least one entry AND the toggle is on.
    func isActive(for field: ApprovedListField) -> Bool {
        _ = version
        return isEnabled(field) && (cache[field]?.ordered.isEmpty == false)
    }

    /// Whether a list file is configured (regardless of enabled toggle).
    func hasListConfigured(for field: ApprovedListField) -> Bool {
        _ = version
        return cache[field] != nil
    }

    func contains(_ value: String, in field: ApprovedListField) -> Bool {
        _ = version
        guard let parsed = cache[field] else { return false }
        return parsed.lookup.contains(Self.normalize(value))
    }

    func canonicalCasing(of value: String, in field: ApprovedListField) -> String? {
        _ = version
        guard let parsed = cache[field] else { return nil }
        return parsed.canonicalByNormalized[Self.normalize(value)]
    }

    func suggestions(prefix: String, in field: ApprovedListField, limit: Int = 12) -> [ApprovedListSuggestion] {
        _ = version
        guard let parsed = cache[field] else { return [] }
        return Self.suggestions(prefix: prefix, in: parsed.ordered, limit: limit)
    }

    /// Canonical entries in source-file order. Caption Workspace uses this read-only snapshot to
    /// combine approved values with other typed autocomplete sources without duplicating parsing.
    func allEntries(for field: ApprovedListField) -> [String] {
        _ = version
        return cache[field]?.ordered ?? []
    }

    /// Capture policy and canonical values together for a single operation.
    func policy(for field: ApprovedListField) -> ApprovedKeywordPolicy {
        _ = version
        return ApprovedKeywordPolicy(enabled: isEnabled(field), mode: mode(for: field),
            allowStructuredBypass: allowStructuredBypass(field),
            canonicalByNormalized: cache[field]?.canonicalByNormalized ?? [:])
    }

    /// Validate a single value against the configured policy for `field`.
    /// Returns `.accept` when the list is inactive, `.acceptCanonical(canonical)` when
    /// the value is in the list (any mode), or `.reject` in Strict mode for non-approved.
    ///
    /// `source` lets callers declare where the value originated; when it is
    /// `.structuredTree` and the per-field "allow structured bypass" toggle is
    /// on, the result is forced to `.accept`.
    func validate(_ value: String, in field: ApprovedListField, source: KeywordSource = .user) -> KeywordValidation {
        policy(for: field).validate(value, source: source)
    }

    /// Validate many values in one pass. `accepted` is canonicalised and deduped
    /// (case-/diacritic-insensitive); `rejected` preserves the input casing for
    /// user-facing messages. Both arrays follow input order.
    func validateBulk(_ values: [String], in field: ApprovedListField, source: KeywordSource = .user) -> (accepted: [String], rejected: [String]) {
        policy(for: field).validateBulk(values, source: source)
    }

    /// Static helper so the same scoring is used for Quick List fallback (caller passes the array).
    static func suggestions(prefix: String, in entries: [String], limit: Int = 12) -> [ApprovedListSuggestion] {
        let p = normalize(prefix)
        guard !p.isEmpty else { return [] }

        // Prefix matches always rank first, so only they may end the scan early. Substring hits
        // are capped on their own: counting them toward the exit let a large vocabulary with many
        // early substring hits stop before reaching its prefix matches.
        let candidateCap = limit * 4
        var prefixMatches: [String] = []
        var substringMatches: [String] = []
        for entry in entries {
            let n = normalize(entry)
            if n.hasPrefix(p) {
                prefixMatches.append(entry)
                if prefixMatches.count >= candidateCap {
                    // Soft early-exit for very large lists once enough prefix candidates are collected.
                    break
                }
            } else if substringMatches.count < candidateCap, n.contains(p) {
                substringMatches.append(entry)
            }
        }

        prefixMatches.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        substringMatches.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }

        let prefixSugs = prefixMatches.prefix(limit).map { ApprovedListSuggestion(canonical: $0, matchKind: .prefix) }
        let remaining = limit - prefixSugs.count
        let substringSugs = remaining > 0
            ? substringMatches.prefix(remaining).map { ApprovedListSuggestion(canonical: $0, matchKind: .substring) }
            : []
        return prefixSugs + substringSugs
    }

    /// Priority-preserving suggestions for folder-linked Mission & Match Roster people.
    /// - When `prefix` is empty, returns prioritized entries immediately (unused before dimmed)
    ///   without dumping global lists, so journalists can pick mission people before typing.
    /// - When `prefix` is non-empty, keeps matching prioritized entries pinned at the top in
    ///   their original priority order (prefix matches before substring matches), followed by
    ///   alphabetically sorted matches from `other`.
    static func prioritizedSuggestions(
        prefix: String,
        prioritized: [(name: String, badge: String?)],
        other: [String],
        excludingNormalized: Set<String> = [],
        dimmedNormalized: Set<String> = [],
        limit: Int = 12
    ) -> [ApprovedListSuggestion] {
        prioritizedSuggestions(
            prefix: prefix,
            prioritizedWithCodes: prioritized.map { ($0.name, $0.badge, []) },
            other: other,
            excludingNormalized: excludingNormalized,
            dimmedNormalized: dimmedNormalized,
            limit: limit
        )
    }

    /// Priority-preserving suggestions with optional shortcut codes (1-based slot numbers such as
    /// `"1"` or roster tags like `"vg7"` / `"h7"`). Supports optional leading `@` (e.g. `@3`, `@vg7`).
    static func prioritizedSuggestions(
        prefix: String,
        prioritizedWithCodes prioritized: [(name: String, badge: String?, codes: [String])],
        other: [String],
        excludingNormalized: Set<String> = [],
        dimmedNormalized: Set<String> = [],
        limit: Int = 12
    ) -> [ApprovedListSuggestion] {
        guard limit > 0 else { return [] }
        let p = normalize(prefix)
        let codeNeedle = prefix
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .drop(while: { $0 == "@" })
        let codeQuery = String(codeNeedle)

        var seen = Set<String>()
        var uniquePrioritized: [(name: String, normalized: String, badge: String?, codes: [String], isDimmed: Bool)] = []
        for entry in prioritized {
            let trimmed = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let norm = normalize(trimmed)
            guard !excludingNormalized.contains(norm), seen.insert(norm).inserted else { continue }
            let cleanCodes = entry.codes.map { $0.lowercased() }.filter { !$0.isEmpty }
            uniquePrioritized.append((trimmed, norm, entry.badge, cleanCodes, dimmedNormalized.contains(norm)))
        }

        if p.isEmpty {
            let active = uniquePrioritized.filter { !$0.isDimmed }
            let dimmed = uniquePrioritized.filter { $0.isDimmed }
            return (active + dimmed).prefix(limit).map {
                ApprovedListSuggestion(
                    canonical: $0.name,
                    matchKind: .prioritized,
                    badge: $0.badge,
                    isDimmed: $0.isDimmed
                )
            }
        }

        var exactCodeMatches: [ApprovedListSuggestion] = []
        var prefixCodeMatches: [ApprovedListSuggestion] = []
        var prioritizedPrefix: [ApprovedListSuggestion] = []
        var prioritizedSubstring: [ApprovedListSuggestion] = []
        var prioritizedDimmedPrefix: [ApprovedListSuggestion] = []
        var prioritizedDimmedSubstring: [ApprovedListSuggestion] = []

        for entry in uniquePrioritized {
            if !codeQuery.isEmpty, entry.codes.contains(codeQuery) {
                exactCodeMatches.append(ApprovedListSuggestion(
                    canonical: entry.name,
                    matchKind: .prioritized,
                    badge: entry.badge,
                    isDimmed: entry.isDimmed
                ))
            } else if !codeQuery.isEmpty, entry.codes.contains(where: { $0.hasPrefix(codeQuery) }) {
                prefixCodeMatches.append(ApprovedListSuggestion(
                    canonical: entry.name,
                    matchKind: .prioritized,
                    badge: entry.badge,
                    isDimmed: entry.isDimmed
                ))
            } else if entry.normalized.hasPrefix(p) {
                let sug = ApprovedListSuggestion(
                    canonical: entry.name,
                    matchKind: .prefix,
                    badge: entry.badge,
                    isDimmed: entry.isDimmed
                )
                if entry.isDimmed { prioritizedDimmedPrefix.append(sug) } else { prioritizedPrefix.append(sug) }
            } else if entry.normalized.contains(p) {
                let sug = ApprovedListSuggestion(
                    canonical: entry.name,
                    matchKind: .substring,
                    badge: entry.badge,
                    isDimmed: entry.isDimmed
                )
                if entry.isDimmed { prioritizedDimmedSubstring.append(sug) } else { prioritizedSubstring.append(sug) }
            }
        }

        let prioritizedMatches = exactCodeMatches + prefixCodeMatches
            + prioritizedPrefix + prioritizedDimmedPrefix
            + prioritizedSubstring + prioritizedDimmedSubstring
        var results = Array(prioritizedMatches.prefix(limit))
        let remaining = limit - results.count
        guard remaining > 0 else { return results }

        var remainingOther: [String] = []
        for raw in other {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let norm = normalize(trimmed)
            guard !excludingNormalized.contains(norm), seen.insert(norm).inserted else { continue }
            remainingOther.append(trimmed)
        }
        let otherMatches = suggestions(prefix: prefix, in: remainingOther, limit: remaining)
        results.append(contentsOf: otherMatches)
        return results
    }

    // MARK: - Internals

    private func bumpVersion() { version &+= 1 }

    private func scheduleReloadFromStore(for field: ApprovedListField) {
        Task { @MainActor [weak self] in
            await self?.reloadFromStore(for: field)
        }
    }

    /// Refreshes one in-memory approved-list snapshot without reading its managed file on
    /// MainActor. Replacement requests cancel their predecessor and only the current complete
    /// actor result may update the observable cache.
    func reloadFromStore(for field: ApprovedListField) async {
        cancelCacheLoad(for: field)
        let key = KeywordListKey.approved(field)
        let requestID = UUID()
        cacheLoadRequestIDs[field] = requestID
        do {
            let sourceURL = try await store.resolveURL(for: key)
            try Task.checkCancellation()
            guard cacheLoadRequestIDs[field] == requestID,
                  store.currentURL(for: key) == sourceURL else { return }
            let persistence = self.persistence
            let task = Task {
                try await persistence.loadEntries(from: sourceURL, requestID: requestID)
            }
            cacheLoadTasks[field] = task

            let result = try await task.value
            guard cacheLoadRequestIDs[field] == requestID else { return }
            cacheLoadRequestIDs[field] = nil
            cacheLoadTasks[field] = nil
            guard store.currentURL(for: key) == sourceURL else {
                await reloadFromStore(for: field)
                return
            }
            switch result {
            case .loaded(let snapshot):
                guard snapshot.requestID == requestID,
                      snapshot.sourceURL == sourceURL else { return }
                installParsed(snapshot.entries, sourcePath: sourceURL.path, for: field)
                loadError = nil
                bumpVersion()
            case .missing:
                cache.removeValue(forKey: field)
                loadError = nil
                bumpVersion()
            case .cancelledBeforeAccess, .cancelledBeforeRead, .cancelledAfterRead:
                break
            }
        } catch {
            guard cacheLoadRequestIDs[field] == requestID else { return }
            cacheLoadRequestIDs[field] = nil
            cacheLoadTasks[field] = nil
            guard !(error is CancellationError) else { return }
            loadError = error.localizedDescription
            bumpVersion()
        }
    }

    private func cancelCacheLoad(for field: ApprovedListField) {
        cacheLoadTasks[field]?.cancel()
        cacheLoadTasks[field] = nil
        cacheLoadRequestIDs[field] = nil
    }

    private func installParsed(_ entries: [String], sourcePath: String, for field: ApprovedListField) {
        var lookup = Set<String>()
        var canonical: [String: String] = [:]
        var ordered: [String] = []
        ordered.reserveCapacity(entries.count)
        for entry in entries {
            let n = Self.normalize(entry)
            guard !n.isEmpty else { continue }
            if lookup.insert(n).inserted {
                canonical[n] = entry
                ordered.append(entry)
            }
        }
        cache[field] = ParsedList(
            ordered: ordered,
            lookup: lookup,
            canonicalByNormalized: canonical,
            sourcePath: sourcePath
        )
    }

    static func normalize(_ s: String) -> String {
        ApprovedKeywordPolicy.normalize(s)
    }
}
