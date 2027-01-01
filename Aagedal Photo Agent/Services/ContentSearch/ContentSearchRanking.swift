import Foundation

/// What the browser tells the user about an image-content search.
nonisolated enum ContentSearchState: Equatable, Sendable {
    case idle
    /// The MobileCLIP model hasn't been downloaded.
    case needsModel
    /// Detecting the query language and translating it to English.
    case preparingQuery
    /// Embedding photos that aren't in the index yet. `query` is nil before anything is typed.
    case indexing(ContentSearchIndex.Progress, query: ContentSearchPreparedQuery?)
    case ready(query: ContentSearchPreparedQuery?)
    case languagePackNeeded(Locale.Language)
    case failed(String)

    var preparedQuery: ContentSearchPreparedQuery? {
        switch self {
        case .indexing(_, let query), .ready(let query): return query
        default: return nil
        }
    }
}

/// Turns raw text–image similarities into the ranked, cut-off list the grid shows.
nonisolated enum ContentSearchRanking {
    /// Minimum score a photo needs to count as a match. CLIP similarities have no absolute scale
    /// (a strong match can score 0.12 for one query and 0.26 for another), so the cutoff adapts
    /// to each query's distribution: a photo must be well above the typical photo in the set
    /// *and* close to the best match.
    static func cutoff(for scores: [Float]) -> Float {
        guard let top = scores.max() else { return .infinity }
        let sorted = scores.sorted()
        let median = sorted[sorted.count / 2]
        return max(median + 0.5 * (top - median), top - 0.06)
    }

    /// `urls` reordered by descending score. Unscored URLs are dropped unless `includeAll`, in
    /// which case they follow the ranked ones in their original order. Ties keep input order.
    static func rank(_ urls: [URL], scores: [URL: Float], includeAll: Bool) -> [URL] {
        let cutoff = includeAll ? -Float.infinity : cutoff(for: Array(scores.values))
        var ranked: [(offset: Int, url: URL, score: Float)] = []
        var unscored: [URL] = []
        for (offset, url) in urls.enumerated() {
            if let score = scores[url] {
                if score >= cutoff { ranked.append((offset, url, score)) }
            } else if includeAll {
                unscored.append(url)
            }
        }
        ranked.sort { $0.score == $1.score ? $0.offset < $1.offset : $0.score > $1.score }
        return ranked.map(\.url) + unscored
    }
}
