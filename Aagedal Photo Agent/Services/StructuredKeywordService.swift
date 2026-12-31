import Foundation
import Observation
import os

private let logger = Logger(subsystem: "com.aagedal.photo-agent", category: "StructuredKeywordService")

/// A flattened reference to a node in the tree along with the path that led to it.
/// Used by search and by the "ancestors + synonyms" expansion when a user double-clicks
/// a node in the picker.
struct StructuredKeywordPath: Hashable {
    /// Ancestors from root → parent of `node` (does NOT include `node` itself).
    /// Container ancestors are present here too; callers decide whether to apply them.
    let ancestors: [StructuredKeyword]
    let node: StructuredKeyword
}

/// Values produced by activating a structured-tree node.
struct StructuredKeywordActivation: Hashable {
    /// The values for the field being browsed: keywords for the keyword tree,
    /// person names for the Person Shown tree.
    let values: [String]
    /// Extra IPTC keywords attached with `#keyword` lines under the activated node.
    let relatedKeywords: [String]
    /// Ancestor names above the activated node. For Person Shown these are
    /// navigation categories that can optionally be applied as IPTC keywords.
    let categoryKeywords: [String]

    var isEmpty: Bool {
        values.isEmpty && relatedKeywords.isEmpty && categoryKeywords.isEmpty
    }
}

/// Descendant people/keywords produced by activating a category (container) node.
struct StructuredKeywordCategoryActivation: Hashable {
    struct Entry: Hashable {
        let name: String
        let parentCategoryName: String?
    }

    let categoryName: String
    let entries: [Entry]
    let relatedKeywords: [String]

    var isEmpty: Bool { entries.isEmpty }
}

@Observable
final class StructuredKeywordService {
    /// Keyword tree: activation includes keyword-ancestors + node + synonyms.
    static let shared = StructuredKeywordService(library: .shared)
    /// The original editable tree, without the active-library aggregation.
    static let legacy = StructuredKeywordService()
    /// Person Shown tree: activation writes the node name + synonyms only —
    /// category ancestors are navigation-only and never applied as names.
    static let personShown = StructuredKeywordService(key: .structuredPersonShown, includesAncestors: false)

    /// Which managed list this service reads/writes (keywords vs person-shown tree).
    @ObservationIgnored private let key: KeywordListKey
    /// When true (keywords), `expand` prepends keyword-kind ancestors. When false
    /// (person-shown), only the activated node's name and synonyms are returned.
    @ObservationIgnored private let includesAncestors: Bool
    @ObservationIgnored private let textImportService: TextFileImportService
    @ObservationIgnored private let storageURL: (KeywordListKey) -> URL
    @ObservationIgnored private let resolveStorageURL: (KeywordListKey) async throws -> URL
    /// False while list sync is on but iCloud is unreachable and the resolved URL is only the
    /// unsettled local fallback; writes there would split the list from its iCloud copy.
    @ObservationIgnored private let isSettledRoute: (URL) -> Bool
    @ObservationIgnored private let persistenceService: KeywordListEditorPersistenceService
    @ObservationIgnored private var importRequestID: UUID?
    @ObservationIgnored private let sourceID = UUID()
    @ObservationIgnored private var loadRequestID: UUID?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    private var isLoadingOwnStore = false

    /// True while this service's own managed list or backing library is still loading from disk.
    var isLoading: Bool {
        isLoadingOwnStore || (library?.isLoading ?? false)
    }


    /// Bumped on any state change so SwiftUI views re-render.
    private var snapshotVersion: Int = 0
    var version: Int { snapshotVersion &+ (library?.version ?? 0) }
    private let library: StructuredKeywordLibrary?

    /// Built once per tree/library revision. Tagging and autocomplete repeatedly resolve
    /// names against vocabularies with thousands of nodes; retain paths and normalized names
    /// instead of walking and allocating ancestor arrays on every keystroke or applied tag.
    @ObservationIgnored private var cachedLookup: LookupIndex?
    private struct LookupEntry {
        let path: StructuredKeywordPath
        let normalizedNames: [String]
        let normalizedTitle: String?
    }
    private struct CategoryLookupEntry {
        let path: StructuredKeywordPath
        let normalizedName: String
        let label: String
        let entries: [StructuredKeywordCategoryActivation.Entry]
    }
    private struct LookupIndex {
        let snapshotVersion: Int
        let libraryVersion: Int?
        var entries: [LookupEntry] = []
        var firstEntryByName: [String: Int] = [:]
        /// Normalized person name / synonym → optional title attached to that node.
        var titleByNormalizedName: [String: String] = [:]
        var nodeNames: [String] = []
        var searchableNames: [String] = []
        var keywordNames: [String] = []
        /// Searchable names where a name shared by several paths ("Brann" the club and "brann"
        /// the fire) is listed once per path as "name — parent path".
        var disambiguatedSearchableNames: [String] = []
        /// Normalized disambiguation label → entry, so accepting a label expands that path.
        var entryByLabel: [String: Int] = [:]
        /// Container categories that contain at least one descendant keyword/person.
        var categoryEntries: [CategoryLookupEntry] = []
        var categoryLabels: [String] = []
        var categoryEntryByLabel: [String: Int] = [:]
        var firstCategoryEntryByName: [String: Int] = [:]
        /// Cached deduplicated descendant keyword/person count per container node ID.
        var descendantCountByNodeID: [UUID: Int] = [:]
        /// Cached mention summaries for inline `@person` / `#keyword` suggestions.
        var mentionNodes: [MentionNodeSummary] = []
    }

    /// Surfaced to Settings if the loaded file failed to parse. nil = no error.
    private(set) var loadError: String?
    /// A failed read cannot safely seed an editor; an empty readable tree remains editable.
    private(set) var hasReadFailure = false

    private var storedRoots: [StructuredKeyword] = []
    /// The managed file's text as last loaded or committed ("" when the file is missing; nil
    /// after a failed read). Editors pass it back to `saveTree` as their save baseline.
    private(set) var loadedText: String?
    var roots: [StructuredKeyword] { library?.roots(including: storedRoots) ?? storedRoots }
    private(set) var sourcePath: String?

    @ObservationIgnored nonisolated(unsafe) private var changeObserver: NSObjectProtocol?

    init(
        key: KeywordListKey = .structured,
        library: StructuredKeywordLibrary? = nil,
        includesAncestors: Bool = true,
        textImportService: TextFileImportService = .shared,
        persistenceService: KeywordListEditorPersistenceService = .shared,
        storageURL: ((KeywordListKey) -> URL)? = nil,
        resolveStorageURL: ((KeywordListKey) async throws -> URL)? = nil,
        isSettledRoute: ((URL) -> Bool)? = nil
    ) {
        self.library = library
        self.key = key
        self.includesAncestors = includesAncestors
        self.textImportService = textImportService
        self.persistenceService = persistenceService
        self.storageURL = storageURL ?? { KeywordListsStore.shared.currentURL(for: $0) }
        if let resolveStorageURL {
            self.resolveStorageURL = resolveStorageURL
        } else if let storageURL {
            self.resolveStorageURL = { storageURL($0) }
        } else {
            self.resolveStorageURL = { try await KeywordListsStore.shared.resolveURL(for: $0) }
        }
        if let isSettledRoute {
            self.isSettledRoute = isSettledRoute
        } else if storageURL != nil || resolveStorageURL != nil {
            // Injected storage is a fixed destination, never an iCloud fallback.
            self.isSettledRoute = { _ in true }
        } else {
            self.isSettledRoute = { KeywordListsStore.shared.isSettledRoute($0) }
        }
        loadFromStore()
        changeObserver = NotificationCenter.default.addObserver(
            forName: .keywordListChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            // Extract the changed key on the notification queue (synchronously),
            // then ship the Sendable key into the main-actor Task and compare
            // there — `KeywordListKey`'s Equatable conformance is main-actor
            // isolated under the module's default isolation, so the match can't
            // run in this nonisolated callback.
            guard
                let changed = note.userInfo?[KeywordListsStore.changedKeyUserInfo] as? KeywordListKey
            else { return }
            let changedSourceID = note.userInfo?[KeywordListsStore.changedSourceIDUserInfo] as? UUID
            Task { @MainActor [weak self] in
                guard let self, changed == self.key, changedSourceID != self.sourceID else { return }
                // Reload through the same actor as writes. A notification may be delivered after
                // a newer commit; its old text must never replace the current durable contents.
                self.loadFromStore()
            }
        }
    }

    nonisolated deinit {
        if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) }
    }

    // MARK: - Public API

    var isLoaded: Bool {
        _ = version
        return !roots.isEmpty
    }

    var rootCount: Int {
        _ = version
        return roots.count
    }

    /// List sync is on but iCloud is unreachable: the shown tree is the local fallback and saves
    /// are refused. Uses the last resolved route (no blocking lookup).
    var isCloudStorageUnavailable: Bool {
        _ = version
        return KeywordListsStore.shared.iCloudEnabled && !isSettledRoute(storageURL(key))
    }

    /// Total number of keyword (non-container) nodes in the tree.
    var keywordCount: Int {
        lookupIndex().entries.count
    }

    /// Imports a user-picked tab-indented file into the managed store. The
    /// file's bytes are copied into the store and parsed; the source URL is no
    /// longer referenced.
    func importListURL(_ url: URL) async throws {
        let requestID = UUID()
        importRequestID = requestID
        defer {
            if importRequestID == requestID {
                importRequestID = nil
            }
        }

        guard !Task.isCancelled else { return }
        let loadResult = try await textImportService.loadText(from: url, requestID: requestID)
        guard importRequestID == requestID else { return }

        let text: String
        switch loadResult {
        case .loaded(let snapshot):
            let parsed = StructuredKeywordParser.parseString(snapshot.text)
            guard !parsed.isEmpty else { throw StructuredKeywordParserError.empty }
            text = snapshot.text
        case .cancelledBeforeRead, .cancelledAfterRead:
            return
        }

        // Source access may wait for a slow or cloud-backed volume. Resolve the active
        // destination only after that work so a routing change cannot strand the import.
        let destinationURL = try await resolveStorageURL(key)
        guard importRequestID == requestID, !Task.isCancelled else { return }
        guard isSettledRoute(destinationURL) else { throw ICloudStorageUnavailableError() }
        let saveResult = try await persistenceService.saveText(
            text,
            to: destinationURL,
            requestID: requestID
        )
        switch saveResult {
        case .committed(let commit):
            // A coordinated write is durable even if this request was cancelled or superseded
            // while it was in progress. Publish its in-memory text so observers never re-read the
            // managed file synchronously on MainActor.
            publish(commit)
        case .cancelledBeforeCommit:
            return
        }
    }

    func cancelImport() {
        importRequestID = nil
    }

    /// Saves an edited tree back to the managed store. Re-serialises through
    /// `StructuredKeywordSerializer` so the on-disk format remains PhotoMechanic-compatible.
    /// `expectedText` (from `loadedText` when the editor opened) refuses the save with
    /// `KeywordListBaselineConflictError` if the file changed since; `nil` overwrites.
    @discardableResult
    func saveTree(_ tree: [StructuredKeyword], expectedText: String? = nil) async throws -> Bool {
        cancelImport()
        invalidateLoad()
        let requestID = UUID()
        importRequestID = requestID
        defer { if importRequestID == requestID { importRequestID = nil } }
        let destination = try await resolveStorageURL(key)
        guard importRequestID == requestID, !Task.isCancelled else { return false }
        guard isSettledRoute(destination) else { throw ICloudStorageUnavailableError() }
        let result = try await persistenceService.saveText(
            StructuredKeywordSerializer.serialize(tree), to: destination,
            expectedText: expectedText, requestID: requestID
        )
        guard case .committed(let commit) = result else { return false }
        publish(commit)
        return true
    }

    func clearList() async throws {
        cancelImport()
        invalidateLoad()
        let requestID = UUID()
        importRequestID = requestID
        defer { if importRequestID == requestID { importRequestID = nil } }
        let destination = try await resolveStorageURL(key)
        guard importRequestID == requestID, !Task.isCancelled else { return }
        let result = try await persistenceService.deleteQuickList(at: destination, requestID: requestID)
        switch result {
        case .removed:
            if importRequestID == requestID, storageURL(key) == destination { clearSnapshot() }
            else { loadFromStore() }
            KeywordListsStore.shared.recordExternalDeletion(to: key, sourceID: sourceID)
        case .missing:
            if importRequestID == requestID, storageURL(key) == destination { clearSnapshot() }
            else { loadFromStore() }
        case .cancelledBeforeAccess, .cancelledBeforeCommit:
            break
        }
    }

    private func publish(_ commit: KeywordListTextSaveCommit) {
        invalidateLoad()
        if importRequestID == commit.requestID,
           storageURL(key) == commit.destinationURL {
            install(text: commit.text)
        } else {
            loadFromStore()
        }
        // Cancellation cannot erase a durable write. All other observers must invalidate too.
        KeywordListsStore.shared.recordExternalWrite(
            to: key, destinationURL: commit.destinationURL,
            text: storageURL(key) == commit.destinationURL ? commit.text : nil, sourceID: sourceID
        )
    }

    /// Computes the keywords to add when the user activates (double-clicks) a node.
    /// Returns the clicked keyword, all keyword-kind ancestors, and the clicked node's
    /// synonyms — in a stable order suitable for appending to an existing keyword list.
    /// Container ancestors and container nodes themselves are skipped.
    func expand(_ path: StructuredKeywordPath) -> [String] {
        return activation(path).values
    }

    /// Computes the full activation payload for a node. For Person Shown trees,
    /// `values` are names while `relatedKeywords` are keywords to add alongside
    /// those names.
    func activation(_ path: StructuredKeywordPath) -> StructuredKeywordActivation {
        var result: [String] = []
        if includesAncestors {
            for ancestor in path.ancestors where ancestor.isKeyword {
                result.append(ancestor.name)
            }
        }
        if path.node.isKeyword {
            result.append(path.node.name)
            result.append(contentsOf: path.node.synonyms)
        }
        return StructuredKeywordActivation(
            values: result,
            relatedKeywords: path.node.relatedKeywords,
            categoryKeywords: path.ancestors
                .map(\.name)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
    }

    /// Expands the keyword node whose canonical name or synonym matches `name`
    /// (case-insensitive) as if it had been activated in the picker — see
    /// `expand(_:)`. Returns nil when no keyword node matches, so callers can
    /// fall back to the plain name. The first match in tree order wins when
    /// the same name or synonym appears under multiple categories.
    func expansion(forName name: String) -> [String]? {
        return activation(forName: name)?.values
    }

    /// Returns the activation payload for the keyword node whose canonical name
    /// or synonym matches `name` case-insensitively.
    func activation(forName name: String) -> StructuredKeywordActivation? {
        let needle = Self.canonicalKey(name)
        guard !needle.isEmpty else { return nil }
        let index = lookupIndex()
        guard let entry = index.entryByLabel[needle] ?? index.firstEntryByName[needle] else { return nil }
        return activation(index.entries[entry].path)
    }

    /// Returns the canonical node name for an exact node-name or synonym match.
    /// Useful for fields that need one resolved display value rather than the
    /// full `expand(_:)` payload.
    func canonicalName(forNameOrSynonym name: String) -> String? {
        let needle = Self.canonicalKey(name)
        guard !needle.isEmpty else { return nil }
        let index = lookupIndex()
        guard let entry = index.firstEntryByName[needle] else { return nil }
        return index.entries[entry].path.node.name
    }

    /// Whether a keyword/person node or synonym matches `name` case-insensitively.
    func containsNameOrSynonym(_ name: String) -> Bool {
        canonicalName(forNameOrSynonym: name) != nil
    }

    /// Returns the optional title attached to the node whose canonical name or
    /// synonym matches `name` case-insensitively.
    func title(forName name: String) -> String? {
        let needle = Self.canonicalKey(name)
        guard !needle.isEmpty else { return nil }
        return lookupIndex().titleByNormalizedName[needle]
    }

    /// Snapshot of all normalized person names (and synonyms) mapped to their
    /// non-empty titles. Safe to pass into nonisolated variable resolution.
    func allTitlesByNormalizedName() -> [String: String] {
        lookupIndex().titleByNormalizedName
    }

    /// Case-insensitive substring search returning up to `limit` matching nodes along with
    /// their ancestor paths. Set `includeContainers: true` to also include non-empty category
    /// nodes ahead of individual leaves (used by Planning so entire groups of people can be added).
    func search(
        _ query: String,
        limit: Int = 200,
        includeContainers: Bool = false
    ) -> [StructuredKeywordPath] {
        let needle = Self.canonicalKey(query)
        guard !needle.isEmpty, limit > 0 else { return [] }
        let index = lookupIndex()
        var results: [StructuredKeywordPath] = []
        if includeContainers {
            for category in index.categoryEntries where category.normalizedName.contains(needle) {
                results.append(category.path)
                if results.count >= limit { return results }
            }
        }
        for entry in index.entries {
            let nameMatch = entry.normalizedNames.contains(where: { $0.contains(needle) })
            let titleMatch = entry.normalizedTitle?.contains(needle) == true
            if nameMatch || titleMatch {
                results.append(entry.path)
                if results.count >= limit { break }
            }
        }
        return results
    }

    /// Returns the cached count of unique descendant keyword/person entries under a container node.
    func descendantCount(for node: StructuredKeyword) -> Int {
        guard node.isContainer else { return 0 }
        if let cached = lookupIndex().descendantCountByNodeID[node.id] {
            return cached
        }
        return descendantEntries(in: node, parentCategoryName: node.name).count
    }

    /// Recursively collects all descendant keyword/person names under `node` in tree order,
    /// de-duplicated case- and canonical-Unicode-insensitively, carrying each entry's immediate
    /// parent category name.
    func descendantEntries(
        in node: StructuredKeyword,
        parentCategoryName: String? = nil
    ) -> [StructuredKeywordCategoryActivation.Entry] {
        var result: [StructuredKeywordCategoryActivation.Entry] = []
        var seen = Set<String>()
        func collect(_ current: StructuredKeyword, currentCategory: String?) {
            for child in current.children {
                if child.isKeyword {
                    let trimmed = child.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, seen.insert(Self.canonicalKey(trimmed)).inserted {
                        result.append(.init(name: trimmed, parentCategoryName: currentCategory))
                    }
                    if child.hasChildren {
                        collect(child, currentCategory: currentCategory)
                    }
                } else {
                    let nextCategory = child.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    collect(child, currentCategory: nextCategory.isEmpty ? currentCategory : nextCategory)
                }
            }
        }
        let initialCategory = parentCategoryName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = node.isContainer ? node.name.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        collect(node, currentCategory: (initialCategory?.isEmpty == false ? initialCategory : nil) ?? fallback)
        return result
    }

    private nonisolated static func canonicalKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .lowercased()
    }

    /// Builds a category activation containing all descendant people/keywords in `path.node`.
    func categoryActivation(for path: StructuredKeywordPath) -> StructuredKeywordCategoryActivation {
        let entries = descendantEntries(in: path.node, parentCategoryName: path.node.name)
        return StructuredKeywordCategoryActivation(
            categoryName: path.node.name,
            entries: entries,
            relatedKeywords: path.node.relatedKeywords
        )
    }

    /// Typeahead labels for all non-empty categories (containers), formatted so typing the
    /// category name is a prefix match (e.g. `"Arbeiderpartiet — Category (12)"`).
    func allSearchableCategoryLabels() -> [String] {
        lookupIndex().categoryLabels
    }

    /// Resolves a category suggestion label (exact match) to its `StructuredKeywordCategoryActivation`.
    func categoryActivation(forLabel label: String) -> StructuredKeywordCategoryActivation? {
        let needle = Self.canonicalKey(label)
        guard !needle.isEmpty else { return nil }
        let index = lookupIndex()
        guard let pos = index.categoryEntryByLabel[needle] else { return nil }
        let entry = index.categoryEntries[pos]
        return StructuredKeywordCategoryActivation(
            categoryName: entry.path.node.name,
            entries: entry.entries,
            relatedKeywords: entry.path.node.relatedKeywords
        )
    }

    /// Resolves either a category suggestion label or a bare category name (case-insensitive)
    /// to its `StructuredKeywordCategoryActivation`.
    func categoryActivation(forNameOrLabel nameOrLabel: String) -> StructuredKeywordCategoryActivation? {
        let needle = Self.canonicalKey(nameOrLabel)
        guard !needle.isEmpty else { return nil }
        let index = lookupIndex()
        guard let pos = index.categoryEntryByLabel[needle] ?? index.firstCategoryEntryByName[needle] else {
            return nil
        }
        let entry = index.categoryEntries[pos]
        return StructuredKeywordCategoryActivation(
            categoryName: entry.path.node.name,
            entries: entry.entries,
            relatedKeywords: entry.path.node.relatedKeywords
        )
    }

    struct MentionNodeSummary: Hashable, Sendable {
        let name: String
        let title: String?
        let synonyms: [String]
        let treePath: String?
        let listLabel: String?
        let isIPTC: Bool
        let expansionValues: [String]
        let relatedKeywords: [String]
        let categoryKeywords: [String]
    }

    /// Snapshot of all keyword/person leaf nodes with their optional title, tree path,
    /// synonyms, and exact activation payload for inline `@person` / `#keyword` suggestions.
    func allMentionNodes() -> [MentionNodeSummary] {
        lookupIndex().mentionNodes
    }

    /// All keyword-node names (excluding container categories and synonyms),
    /// de-duplicated case-insensitively, in tree order. Used to populate name
    /// pickers / autocomplete where only the canonical names are wanted.
    func allNodeNames() -> [String] {
        lookupIndex().nodeNames
    }

    /// All searchable names for keyword nodes, including synonyms. Canonical
    /// node names are emitted before their synonyms so autocomplete keeps the
    /// primary spelling first while still allowing alias searches.
    func allSearchableNames() -> [String] {
        lookupIndex().searchableNames
    }

    /// Typeahead candidates for the keyword field. Like `allSearchableNames()`, except a name
    /// that occurs under several paths is offered once per path, labelled with its parent path
    /// ("tennis — sport"), and `activation(forName:)` expands exactly the chosen path. Only for
    /// callers that resolve the accepted suggestion through `activation(forName:)`.
    func allDisambiguatedSearchableNames() -> [String] {
        lookupIndex().disambiguatedSearchableNames
    }

    /// Separator between a keyword and its parent path in a disambiguated suggestion.
    nonisolated static let disambiguationSeparator = " — "

    /// Flattens the tree into a list of (node, ancestors) pairs whose nodes are
    /// keyword-kind only. Used by the bypass-toggle flow to enumerate every
    /// keyword the user could pick via the structured tree.
    func allKeywordNames() -> [String] {
        lookupIndex().keywordNames
    }

    // MARK: - Internals

    private func lookupIndex() -> LookupIndex {
        // Read both observable revisions even on a cache hit so SwiftUI retains invalidation.
        let currentSnapshot = snapshotVersion
        let currentLibrary = library?.version
        if let cachedLookup, cachedLookup.snapshotVersion == currentSnapshot,
           cachedLookup.libraryVersion == currentLibrary { return cachedLookup }
        var index = LookupIndex(snapshotVersion: currentSnapshot, libraryVersion: currentLibrary)
        var seenNodes = Set<String>()
        var seenSearchable = Set<String>()
        // Library roots are per-list group containers; the IPTC Media Topics group is a shared
        // reference vocabulary, so a user's own entry for the same name always wins.
        let rootsAreGroups = library != nil
        var isIPTCEntry: [Bool] = []
        var entriesByName: [String: [Int]] = [:]
        var rawCategories: [(path: StructuredKeywordPath, entries: [StructuredKeywordCategoryActivation.Entry])] = []
        // Bottom-up single pass to collect descendant entries per container without O(N*depth) re-walks.
        var containerDescendants: [UUID: [StructuredKeywordCategoryActivation.Entry]] = [:]
        @discardableResult
        func computeDescendants(
            _ node: StructuredKeyword,
            currentCategory: String?
        ) -> [StructuredKeywordCategoryActivation.Entry] {
            var entries: [StructuredKeywordCategoryActivation.Entry] = []
            var seen = Set<String>()
            let nextCategory: String?
            if node.isContainer {
                let trimmed = node.name.trimmingCharacters(in: .whitespacesAndNewlines)
                nextCategory = trimmed.isEmpty ? currentCategory : trimmed
            } else {
                nextCategory = currentCategory
            }
            for child in node.children {
                if child.isKeyword {
                    let trimmed = child.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, seen.insert(Self.canonicalKey(trimmed)).inserted {
                        entries.append(.init(name: trimmed, parentCategoryName: nextCategory))
                    }
                    if child.hasChildren {
                        for grand in computeDescendants(child, currentCategory: nextCategory) {
                            if seen.insert(Self.canonicalKey(grand.name)).inserted {
                                entries.append(grand)
                            }
                        }
                    }
                } else {
                    for grand in computeDescendants(child, currentCategory: nextCategory) {
                        if seen.insert(Self.canonicalKey(grand.name)).inserted {
                            entries.append(grand)
                        }
                    }
                }
            }
            if node.isContainer {
                containerDescendants[node.id] = entries
                index.descendantCountByNodeID[node.id] = entries.count
            }
            return entries
        }

        for root in roots {
            _ = computeDescendants(root, currentCategory: nil)
            let isIPTC = rootsAreGroups && root.id == StructuredKeywordLibrary.iptcGroupID
            walk(root, ancestors: []) { node, ancestors in
                if node.isContainer {
                    // Skip synthetic library group headers; index real user categories that hold entries.
                    let isSyntheticGroup = rootsAreGroups && ancestors.isEmpty
                    let trimmedName = node.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !isSyntheticGroup, !trimmedName.isEmpty,
                       let descendants = containerDescendants[node.id], !descendants.isEmpty {
                        rawCategories.append((
                            path: StructuredKeywordPath(ancestors: ancestors, node: node),
                            entries: descendants
                        ))
                    }
                    return true
                }
                guard node.isKeyword else { return true }
                let names = [node.name] + node.synonyms
                let normalized = names.map { Self.canonicalKey($0) }
                let trimmedTitle = node.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedTitle = (trimmedTitle?.isEmpty == false) ? trimmedTitle : nil
                let position = index.entries.count
                let entryPath = StructuredKeywordPath(ancestors: ancestors, node: node)
                index.entries.append(.init(path: entryPath,
                                           normalizedNames: normalized,
                                           normalizedTitle: resolvedTitle.map(Self.canonicalKey)))
                isIPTCEntry.append(isIPTC)

                let visibleAncestors = rootsAreGroups ? Array(ancestors.dropFirst()) : ancestors
                let breadcrumb = visibleAncestors
                    .map(\.name)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " › ")
                let listLabel = rootsAreGroups ? ancestors.first?.name : nil
                let act = self.activation(entryPath)
                index.mentionNodes.append(MentionNodeSummary(
                    name: node.name,
                    title: resolvedTitle,
                    synonyms: node.synonyms,
                    treePath: breadcrumb.isEmpty ? nil : breadcrumb,
                    listLabel: listLabel,
                    isIPTC: isIPTC,
                    expansionValues: act.values,
                    relatedKeywords: act.relatedKeywords,
                    categoryKeywords: act.categoryKeywords
                ))
                for canonical in normalized where !canonical.isEmpty {
                    if let existing = index.firstEntryByName[canonical] {
                        if isIPTCEntry[existing], !isIPTC { index.firstEntryByName[canonical] = position }
                    } else {
                        index.firstEntryByName[canonical] = position
                    }
                    if let resolvedTitle, index.titleByNormalizedName[canonical] == nil {
                        index.titleByNormalizedName[canonical] = resolvedTitle
                    }
                    if entriesByName[canonical]?.last != position {
                        entriesByName[canonical, default: []].append(position)
                    }
                }
                if !node.name.isEmpty, seenNodes.insert(node.name.lowercased()).inserted {
                    index.nodeNames.append(node.name)
                }
                for name in names {
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, seenSearchable.insert(trimmed.lowercased()).inserted {
                        index.searchableNames.append(trimmed)
                    }
                }
                index.keywordNames.append(contentsOf: names)
                return true
            }
        }
        buildDisambiguation(into: &index, entriesByName: entriesByName,
                            isIPTCEntry: isIPTCEntry, rootsAreGroups: rootsAreGroups)
        buildCategoryIndex(into: &index, rawCategories: rawCategories, rootsAreGroups: rootsAreGroups)
        cachedLookup = index
        return index
    }

    private func buildCategoryIndex(
        into index: inout LookupIndex,
        rawCategories: [(path: StructuredKeywordPath, entries: [StructuredKeywordCategoryActivation.Entry])],
        rootsAreGroups: Bool
    ) {
        var countsByName: [String: Int] = [:]
        for item in rawCategories {
            let key = Self.canonicalKey(item.path.node.name)
            countsByName[key, default: 0] += 1
        }
        // Pre-compute base labels without group prefix to detect collisions across lists.
        func formatLabel(
            for item: (path: StructuredKeywordPath, entries: [StructuredKeywordCategoryActivation.Entry]),
            includeGroup: Bool
        ) -> String {
            let name = item.path.node.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = Self.canonicalKey(name)
            let count = item.entries.count
            guard (countsByName[normalized] ?? 0) > 1 else {
                return String(localized: "\(name) — Category (\(count))", comment: "Typeahead label for a keyword category; the number is how many keywords it holds")
            }
            let ancestors = (rootsAreGroups && !includeGroup)
                ? Array(item.path.ancestors.dropFirst())
                : item.path.ancestors
            let parentContext = ancestors.map(\.name).joined(separator: " > ")
            return parentContext.isEmpty
                ? String(localized: "\(name) — Category (\(count))", comment: "Typeahead label for a keyword category; the number is how many keywords it holds")
                : String(localized: "\(name) — \(parentContext) · Category (\(count))", comment: "Typeahead label for a keyword category with its parent path; the number is how many keywords it holds")
        }
        var baseLabelCounts: [String: Int] = [:]
        for item in rawCategories {
            baseLabelCounts[Self.canonicalKey(formatLabel(for: item, includeGroup: false)), default: 0] += 1
        }

        var seenLabels = Set<String>()
        for item in rawCategories {
            let name = item.path.node.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = Self.canonicalKey(name)
            let baseLabel = formatLabel(for: item, includeGroup: false)
            var candidateLabel: String
            if rootsAreGroups && (baseLabelCounts[Self.canonicalKey(baseLabel)] ?? 0) > 1 {
                candidateLabel = formatLabel(for: item, includeGroup: true)
            } else {
                candidateLabel = baseLabel
            }
            if !seenLabels.insert(Self.canonicalKey(candidateLabel)).inserted {
                var ordinal = 2
                while !seenLabels.insert(Self.canonicalKey("\(candidateLabel) #\(ordinal)")).inserted {
                    ordinal += 1
                }
                candidateLabel = "\(candidateLabel) #\(ordinal)"
            }
            let normalizedLabel = Self.canonicalKey(candidateLabel)
            let position = index.categoryEntries.count
            index.categoryEntries.append(CategoryLookupEntry(
                path: item.path,
                normalizedName: normalized,
                label: candidateLabel,
                entries: item.entries
            ))
            if index.firstCategoryEntryByName[normalized] == nil {
                index.firstCategoryEntryByName[normalized] = position
            }
            index.categoryEntryByLabel[normalizedLabel] = position
            index.categoryLabels.append(candidateLabel)
        }
    }

    private func buildDisambiguation(
        into index: inout LookupIndex,
        entriesByName: [String: [Int]],
        isIPTCEntry: [Bool],
        rootsAreGroups: Bool
    ) {
        // Labels per ambiguous name, computed once per name.
        var labelsByName: [String: [Int: String]] = [:]
        func labels(for key: String, positions: [Int]) -> [Int: String] {
            if let cached = labelsByName[key] { return cached }
            func context(_ position: Int, includeGroup: Bool) -> String {
                let path = index.entries[position].path
                let ancestors = rootsAreGroups ? Array(path.ancestors.dropFirst()) : path.ancestors
                var parts = ancestors.map(\.name)
                // A synonym match names its node too, since the node is what gets applied.
                if Self.canonicalKey(path.node.name) != key { parts.append(path.node.name) }
                let group = rootsAreGroups ? path.ancestors.first?.name : nil
                if includeGroup || parts.isEmpty, let group { parts.insert(group, at: 0) }
                return parts.joined(separator: " > ")
            }
            var contexts = Dictionary(uniqueKeysWithValues: positions.map { ($0, context($0, includeGroup: false)) })
            if Set(contexts.values).count < contexts.count {
                contexts = Dictionary(uniqueKeysWithValues: positions.map { ($0, context($0, includeGroup: true)) })
            }
            labelsByName[key] = contexts
            return contexts
        }

        // User trees first, then IPTC, each in tree order.
        let order = index.entries.indices.filter { !isIPTCEntry[$0] } + index.entries.indices.filter { isIPTCEntry[$0] }
        var seen = Set<String>()
        for position in order {
            let path = index.entries[position].path
            for name in [path.node.name] + path.node.synonyms {
                let display = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !display.isEmpty else { continue }
                let key = Self.canonicalKey(display)
                let positions = entriesByName[key] ?? [position]
                guard positions.count > 1, let context = labels(for: key, positions: positions)[position],
                      !context.isEmpty else {
                    if seen.insert(key).inserted {
                        index.disambiguatedSearchableNames.append(display)
                    }
                    continue
                }
                let label = display + Self.disambiguationSeparator + context
                let normalizedLabel = Self.canonicalKey(label)
                guard index.entryByLabel[normalizedLabel] == nil else { continue }
                index.entryByLabel[normalizedLabel] = position
                if seen.insert(normalizedLabel).inserted {
                    index.disambiguatedSearchableNames.append(label)
                }
            }
        }
    }

    private func bumpVersion() {
        snapshotVersion &+= 1
        cachedLookup = nil
    }

    private func invalidateLoad() {
        loadTask?.cancel()
        loadTask = nil
        loadRequestID = nil
        isLoadingOwnStore = false
    }

    private func clearSnapshot() {
        invalidateLoad()
        storedRoots = []
        sourcePath = nil
        loadedText = ""
        loadError = nil
        hasReadFailure = false
        bumpVersion()
    }

    /// Editors await the initial disk snapshot before constructing their editable tree.
    func reload() async {
        loadFromStore()
        // A notification can replace the task while this caller awaits it. Editors must
        // follow that replacement rather than seeding their tree from the cancelled load.
        while let task = loadTask {
            let requestID = loadRequestID
            await task.value
            guard !Task.isCancelled, loadRequestID != requestID else { return }
        }
    }

    private func loadFromStore() {
        invalidateLoad()
        let requestID = UUID()
        loadRequestID = requestID
        isLoadingOwnStore = true
        let persistence = persistenceService
        loadTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.loadRequestID == requestID {
                    self.isLoadingOwnStore = false
                }
            }
            let source: URL
            do {
                source = try await self.resolveStorageURL(self.key)
            } catch {
                guard !Task.isCancelled, self.loadRequestID == requestID else { return }
                self.installReadFailure(self.key == .structuredPersonShown
                    ? String(localized: "Could not resolve Person Names storage.")
                    : String(localized: "Could not resolve structured keywords storage."))
                return
            }
            guard !Task.isCancelled, self.loadRequestID == requestID else { return }
            do {
                let result = try await persistence.loadText(from: source, requestID: requestID)
                guard !Task.isCancelled, self.loadRequestID == requestID else { return }
                guard self.storageURL(self.key) == source else {
                    self.loadFromStore()
                    return
                }
                switch result {
                case .loaded(_, _, let text): self.install(text: text)
                case .missing: self.installMissing()
                case .cancelled: break
                }
            } catch {
                guard !Task.isCancelled, self.loadRequestID == requestID else { return }
                guard self.storageURL(self.key) == source else {
                    self.loadFromStore()
                    return
                }
                self.installReadFailure(self.key == .structuredPersonShown
                    ? String(localized: "Could not read Person Names file.")
                    : String(localized: "Could not read structured keywords file."))
            }
        }
    }

    // Editors reload from disk on every reload trigger, and Settings bumps that trigger on every
    // version change. A reload that finds what is already installed must therefore not bump the
    // version, or the editor and its host reload each other forever (the editor never leaves its
    // loading state and shows an empty, disabled tree).

    private func installMissing() {
        if storedRoots.isEmpty, sourcePath == nil, loadedText == "", loadError == nil, !hasReadFailure {
            return
        }
        clearSnapshot()
    }

    private func installReadFailure(_ message: String) {
        if storedRoots.isEmpty, sourcePath == nil, loadedText == nil, hasReadFailure, loadError == message {
            return
        }
        clearSnapshot()
        loadError = message
        hasReadFailure = true
        loadedText = nil
    }

    private func install(text: String) {
        if !hasReadFailure, loadedText == text, sourcePath == storageURL(key).path {
            return
        }
        let parsed = StructuredKeywordParser.parseString(text)
        hasReadFailure = false
        storedRoots = parsed
        loadedText = text
        sourcePath = storageURL(key).path
        loadError = parsed.isEmpty ? String(localized: "File contained no keywords.") : nil
        bumpVersion()
    }

    /// Depth-first walk. The visitor returns `false` to stop the walk early.
    @discardableResult
    private func walk(
        _ node: StructuredKeyword,
        ancestors: [StructuredKeyword],
        visit: (StructuredKeyword, [StructuredKeyword]) -> Bool
    ) -> Bool {
        if !visit(node, ancestors) { return false }
        let childAncestors = ancestors + [node]
        for child in node.children {
            if !walk(child, ancestors: childAncestors, visit: visit) { return false }
        }
        return true
    }
}
