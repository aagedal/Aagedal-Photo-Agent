import Foundation

/// Serializable snapshot of the browser's Bridge-style tab/split layout and open folders.
/// Machine-local (contains file URLs and security-scoped bookmarks) and excluded from iCloud
/// preference sync.
nonisolated struct BrowserPaneSessionSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1

    struct Pane: Codable, Equatable, Sendable {
        let id: UUID
        var folderURL: URL?
        var bookmarkData: Data?
    }

    struct GroupNode: Codable, Equatable, Sendable {
        let id: UUID
        var paneIDs: [UUID]
        var selectedPaneID: UUID
    }

    struct SplitNode: Codable, Equatable, Sendable {
        let id: UUID
        var axis: BrowserPaneAxis
        var children: [Node]
        var fractions: [Double]
    }

    indirect enum Node: Codable, Equatable, Sendable {
        case group(GroupNode)
        case split(SplitNode)
    }

    var version: Int = currentVersion
    var panes: [Pane]
    var primaryPaneID: UUID
    var activePaneID: UUID
    var root: Node

    /// Directory URLs open across the snapshot, deduplicated in reading order.
    var folderURLs: [URL] {
        var seen: Set<URL> = []
        var result: [URL] = []
        for pane in panes {
            guard let url = pane.folderURL.map(Self.normalizedFolderURL),
                  seen.insert(url).inserted else { continue }
            result.append(url)
        }
        return result
    }

    /// Standardizes lexical `.`/`..` segments and trailing slashes so equivalent directory
    /// spellings share one cache entry and compare equal.
    static func normalizedFolderURL(_ url: URL) -> URL {
        let standardized = url.standardizedFileURL
        return URL(fileURLWithPath: standardized.path, isDirectory: true)
    }

    /// Repairs corrupted, oversized, or externally edited snapshots so restoring can never
    /// violate `BrowserPaneTree` invariants (empty groups, duplicate pane IDs, single-child
    /// splits, nested same-axis splits, invalid fractions, or > `maxPaneCount` panes).
    /// Returns `nil` if no valid panes remain.
    func sanitized(maxPaneCount: Int) -> BrowserPaneSessionSnapshot? {
        guard maxPaneCount > 0 else { return nil }

        // Index declared panes (first occurrence wins) with normalized directory URLs.
        var panesByID: [UUID: Pane] = [:]
        panesByID.reserveCapacity(panes.count)
        for pane in panes where panesByID[pane.id] == nil {
            panesByID[pane.id] = Pane(
                id: pane.id,
                folderURL: pane.folderURL.map(Self.normalizedFolderURL),
                bookmarkData: pane.bookmarkData
            )
        }
        guard !panesByID.isEmpty else { return nil }

        // Collect unique valid pane IDs referenced by the tree in reading order.
        var referencedOrder: [UUID] = []
        var seenInOrder: Set<UUID> = []
        func collectOrder(_ node: Node) {
            switch node {
            case .group(let group):
                for id in group.paneIDs where panesByID[id] != nil {
                    if seenInOrder.insert(id).inserted {
                        referencedOrder.append(id)
                    }
                }
            case .split(let split):
                for child in split.children { collectOrder(child) }
            }
        }
        collectOrder(root)
        guard !referencedOrder.isEmpty else { return nil }

        // Cap at maxPaneCount, always keeping `primaryPaneID` if it appears in the tree.
        var allowedIDs = Set(referencedOrder.prefix(maxPaneCount))
        if seenInOrder.contains(primaryPaneID), !allowedIDs.contains(primaryPaneID) {
            if let last = referencedOrder.prefix(maxPaneCount).last {
                allowedIDs.remove(last)
            }
            allowedIDs.insert(primaryPaneID)
        }

        // Prune and normalize the tree, keeping each allowed pane at its first occurrence.
        var emittedIDs: Set<UUID> = []
        func prune(_ node: Node) -> Node? {
            switch node {
            case .group(let group):
                var kept: [UUID] = []
                for id in group.paneIDs where allowedIDs.contains(id) {
                    if emittedIDs.insert(id).inserted {
                        kept.append(id)
                    }
                }
                guard !kept.isEmpty else { return nil }
                let selected = kept.contains(group.selectedPaneID) ? group.selectedPaneID : kept[0]
                return .group(GroupNode(id: group.id, paneIDs: kept, selectedPaneID: selected))

            case .split(let split):
                let sourceFractions: [Double] = if split.fractions.count == split.children.count {
                    split.fractions
                } else {
                    Array(repeating: 1.0, count: split.children.count)
                }
                var children: [Node] = []
                var fractions: [Double] = []
                for (child, rawFraction) in zip(split.children, sourceFractions) {
                    guard let kept = prune(child) else { continue }
                    let weight = rawFraction.isFinite ? max(rawFraction, 0.0001) : 0.0001
                    if case .split(let inner) = kept, inner.axis == split.axis {
                        children.append(contentsOf: inner.children)
                        fractions.append(contentsOf: Self.normalizedFractions(inner.fractions).map { $0 * weight })
                    } else {
                        children.append(kept)
                        fractions.append(weight)
                    }
                }
                guard !children.isEmpty else { return nil }
                if children.count == 1 { return children[0] }
                return .split(SplitNode(
                    id: split.id,
                    axis: split.axis,
                    children: children,
                    fractions: Self.normalizedFractions(fractions)
                ))
            }
        }

        guard var normalizedRoot = prune(root) else { return nil }

        // Gather final panes in reading order.
        var orderedPanes: [Pane] = []
        var firstGroupSelected: UUID?
        func collectFinal(_ node: Node) {
            switch node {
            case .group(let group):
                if firstGroupSelected == nil { firstGroupSelected = group.selectedPaneID }
                for id in group.paneIDs {
                    if let pane = panesByID[id] { orderedPanes.append(pane) }
                }
            case .split(let split):
                for child in split.children { collectFinal(child) }
            }
        }
        collectFinal(normalizedRoot)
        guard let firstPaneID = orderedPanes.first?.id else { return nil }

        let resolvedPrimaryID = emittedIDs.contains(primaryPaneID) ? primaryPaneID : firstPaneID
        let resolvedActiveID = emittedIDs.contains(activePaneID)
            ? activePaneID
            : (firstGroupSelected ?? resolvedPrimaryID)

        // Guarantee the active pane is selected in its containing group.
        func selecting(_ target: UUID, in node: Node) -> Node {
            switch node {
            case .group(var group):
                if group.paneIDs.contains(target) {
                    group.selectedPaneID = target
                }
                return .group(group)
            case .split(var split):
                split.children = split.children.map { selecting(target, in: $0) }
                return .split(split)
            }
        }
        normalizedRoot = selecting(resolvedActiveID, in: normalizedRoot)

        return BrowserPaneSessionSnapshot(
            version: Self.currentVersion,
            panes: orderedPanes,
            primaryPaneID: resolvedPrimaryID,
            activePaneID: resolvedActiveID,
            root: normalizedRoot
        )
    }

    private static func normalizedFractions(_ fractions: [Double]) -> [Double] {
        guard !fractions.isEmpty else { return [] }
        let positive = fractions.map { $0.isFinite ? max($0, 0.0001) : 0.0001 }
        let total = positive.reduce(0, +)
        guard total > 0 else { return fractions.map { _ in 1 / Double(fractions.count) } }
        return positive.map { $0 / total }
    }
}

/// Local-only persistence for the last image actively edited (Develop) or reviewed (Review).
/// On launch the app always opens on Organize, and safely pre-selects this image if its
/// restored folder and file are still present.
nonisolated enum LastSessionImageStore {
    static func load(
        from store: UserDefaults = AppDefaults.store,
        key: String = UserDefaultsKeys.lastSessionImagePath
    ) -> URL? {
        guard let path = store.string(forKey: key), !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    static func save(
        _ imageURL: URL?,
        to store: UserDefaults = AppDefaults.store,
        key: String = UserDefaultsKeys.lastSessionImagePath
    ) {
        guard let imageURL else {
            store.removeObject(forKey: key)
            return
        }
        store.set(imageURL.standardizedFileURL.path, forKey: key)
    }

    /// Resolves the saved image against the loaded image URLs of the restored folder.
    /// Returns `nil` silently if the folder changed, the file was deleted/moved, or it is
    /// not currently visible in the folder.
    static func matchingImageURL(
        savedImageURL: URL?,
        inFolder folderURL: URL?,
        visibleImageURLs: [URL]
    ) -> URL? {
        guard let saved = savedImageURL?.standardizedFileURL,
              folderURL != nil else {
            return nil
        }
        return visibleImageURLs.first { $0.standardizedFileURL == saved }
    }
}
