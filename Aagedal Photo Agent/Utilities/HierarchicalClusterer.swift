import Foundation

/// Deterministic average-linkage agglomerative clustering shared across face grouping
/// and FaceLens clustering.
nonisolated enum HierarchicalClusterer {
    static func cluster<T>(
        _ items: [T],
        threshold: Float,
        distance: (T, T) -> Float?
    ) -> [[T]] {
        guard !items.isEmpty else { return [] }

        var clusters: [Int: [T]] = Dictionary(uniqueKeysWithValues: items.indices.map { ($0, [items[$0]]) })
        var activeIndices = Set(0..<items.count)
        var nextClusterID = items.count

        var distanceMatrix: [Int64: Float] = [:]
        for i in 0..<items.count {
            if Task.isCancelled { break }
            for j in (i + 1)..<items.count {
                if let d = distance(items[i], items[j]) {
                    distanceMatrix[distanceKey(i, j)] = d
                }
            }
        }

        while activeIndices.count > 1 {
            if Task.isCancelled { break }

            var minDistance = Float.infinity
            var minI = 0
            var minJ = 0
            let active = activeIndices.sorted()
            for ai in 0..<active.count {
                for aj in (ai + 1)..<active.count {
                    let key = distanceKey(active[ai], active[aj])
                    if let d = distanceMatrix[key], d < minDistance {
                        minDistance = d
                        minI = active[ai]
                        minJ = active[aj]
                    }
                }
            }

            if minDistance > threshold { break }

            guard let left = clusters[minI], let right = clusters[minJ] else { break }
            let merged = left + right
            activeIndices.remove(minI)
            activeIndices.remove(minJ)
            let mergedID = nextClusterID
            nextClusterID += 1
            clusters[mergedID] = merged

            for otherID in activeIndices {
                guard let other = clusters[otherID] else { continue }
                if let d = averageLinkage(merged, other, distance: distance) {
                    distanceMatrix[distanceKey(otherID, mergedID)] = d
                }
            }
            activeIndices.insert(mergedID)
        }

        return activeIndices.sorted().compactMap { clusters[$0] }
    }

    static func averageLinkage<T>(
        _ cluster1: [T],
        _ cluster2: [T],
        distance: (T, T) -> Float?
    ) -> Float? {
        var total: Float = 0
        var count = 0
        for a in cluster1 {
            for b in cluster2 {
                if let d = distance(a, b) {
                    total += d
                    count += 1
                }
            }
        }
        return count > 0 ? total / Float(count) : nil
    }

    private static func distanceKey(_ i: Int, _ j: Int) -> Int64 {
        let (a, b) = i < j ? (i, j) : (j, i)
        return (Int64(a) &<< 32) | Int64(b)
    }
}
