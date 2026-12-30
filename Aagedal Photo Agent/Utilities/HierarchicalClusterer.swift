import Foundation

/// Deterministic average-linkage agglomerative clustering shared across face grouping
/// and FaceLens clustering.
nonisolated enum HierarchicalClusterer {
    /// - Parameter conflictKey: items with the same key never end up in one cluster (for faces:
    ///   one person appears once per photo). Nil disables the rule.
    static func cluster<T>(
        _ items: [T],
        threshold: Float,
        conflictKey: ((T) -> String)? = nil,
        distance: (T, T) -> Float?
    ) -> [[T]] {
        guard !items.isEmpty else { return [] }

        var clusters: [Int: [T]] = Dictionary(uniqueKeysWithValues: items.indices.map { ($0, [items[$0]]) })
        var activeIndices = Set(0..<items.count)
        var nextClusterID = items.count
        // Keys per cluster. A conflict is permanent (key sets only grow), so a conflicting pair
        // simply never gets a distance and can never be the closest pair.
        var keys: [Int: Set<String>] = [:]
        if let conflictKey {
            for index in items.indices { keys[index] = [conflictKey(items[index])] }
        }
        func conflicts(_ a: Int, _ b: Int) -> Bool {
            guard let ka = keys[a], let kb = keys[b] else { return false }
            return !ka.isDisjoint(with: kb)
        }

        var distanceMatrix: [Int64: Float] = [:]
        for i in 0..<items.count {
            if Task.isCancelled { break }
            for j in (i + 1)..<items.count {
                if conflicts(i, j) { continue }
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
            if conflictKey != nil {
                keys[mergedID] = (keys[minI] ?? []).union(keys[minJ] ?? [])
                keys[minI] = nil
                keys[minJ] = nil
            }

            for otherID in activeIndices {
                guard let other = clusters[otherID] else { continue }
                if conflicts(otherID, mergedID) { continue }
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
