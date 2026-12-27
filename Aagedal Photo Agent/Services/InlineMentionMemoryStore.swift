import Foundation

/// Remembers which `@person` or `#keyword` suggestion the user chose after typing a prefix,
/// so frequently picked people/keywords surface first the next time those first letter(s) are typed.
final class InlineMentionMemoryStore {
    static let shared = InlineMentionMemoryStore()

    private struct Entry: Codable {
        var kind: InlineMentionTriggerKind
        var prefix: String
        var normalizedValue: String
        var count: Int
        var lastUsed: Date
    }

    private let store: UserDefaults
    private let key: String
    private let maxEntries: Int
    private var entries: [Entry]

    init(
        store: UserDefaults = AppDefaults.store,
        key: String = UserDefaultsKeys.inlineMentionMemory,
        maxEntries: Int = 250
    ) {
        self.store = store
        self.key = key
        self.maxEntries = maxEntries
        if let data = store.data(forKey: key),
           let decoded = try? JSONDecoder().decode([Entry].self, from: data) {
            self.entries = decoded
        } else {
            self.entries = []
        }
    }

    /// Returns memory scores keyed by normalized canonical value for `(kind, query)`.
    func scores(
        for kind: InlineMentionTriggerKind,
        query: String
    ) -> [String: InlineMentionMemoryScore] {
        let normalizedPrefix = InlineMentionService.normalized(query)
        guard !normalizedPrefix.isEmpty else { return [:] }
        var result: [String: InlineMentionMemoryScore] = [:]
        for entry in entries where entry.kind == kind && entry.prefix == normalizedPrefix {
            result[entry.normalizedValue] = InlineMentionMemoryScore(
                count: entry.count,
                lastUsed: entry.lastUsed
            )
        }
        return result
    }

    /// Records a user pick for the typed query prefix (and its leading 1–4 character sub-prefixes
    /// so typing `@j` learns from picks made after `@j` or `@jo`).
    /// Pass `match.memoryKey` as `canonicalValue` when distinguishing homonyms across tree paths.
    func recordSelection(
        kind: InlineMentionTriggerKind,
        query: String,
        canonicalValue: String,
        now: Date = Date()
    ) {
        let normalizedQuery = InlineMentionService.normalized(query)
        let normalizedValue = canonicalValue
            .split(separator: "|", omittingEmptySubsequences: false)
            .map { InlineMentionService.canonicalKey(String($0)) }
            .joined(separator: "|")
        guard !normalizedQuery.isEmpty, !normalizedValue.isEmpty else { return }

        var prefixes: [String] = []
        let upper = min(normalizedQuery.count, 4)
        for length in 1...upper {
            prefixes.append(String(normalizedQuery.prefix(length)))
        }
        if normalizedQuery.count > 4 {
            prefixes.append(normalizedQuery)
        }

        for prefix in prefixes {
            if let idx = entries.firstIndex(where: {
                $0.kind == kind && $0.prefix == prefix && $0.normalizedValue == normalizedValue
            }) {
                entries[idx].count += 1
                entries[idx].lastUsed = now
            } else {
                entries.append(Entry(
                    kind: kind,
                    prefix: prefix,
                    normalizedValue: normalizedValue,
                    count: 1,
                    lastUsed: now
                ))
            }
        }

        if entries.count > maxEntries {
            entries.sort { $0.lastUsed > $1.lastUsed }
            entries = Array(entries.prefix(maxEntries))
        }

        if let data = try? JSONEncoder().encode(entries) {
            store.set(data, forKey: key)
        }
    }

    func clear() {
        entries.removeAll()
        store.removeObject(forKey: key)
    }
}
