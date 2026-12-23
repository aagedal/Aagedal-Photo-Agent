import CoreGraphics
import Foundation

/// Exact identity for one bounded Pixel Analysis visualization.
///
/// The source identifier includes the file, representation, orientation, and Develop render
/// token. Pixel geometry is included independently so a decoder-policy change cannot reuse a
/// raster produced at a different preview size.
nonisolated struct AnalysisDerivedViewCacheKey: Hashable, Sendable {
    let sourceIdentifier: String
    let mode: AnalysisPixelViewMode
    let channel: AnalysisPixelChannel
    let isInteracting: Bool
    let levelSweepCenter: Int
    let pixelWidth: Int
    let pixelHeight: Int

    init(
        sourceIdentifier: String,
        mode: AnalysisPixelViewMode,
        source: CGImage,
        levelSweepCenter: Int = 128,
        channel: AnalysisPixelChannel = .rgb,
        isInteracting: Bool = false
    ) {
        self.sourceIdentifier = sourceIdentifier
        self.mode = mode
        self.channel = mode == .alpha ? .rgb : channel
        self.isInteracting = mode == .levelSweep && isInteracting
        self.levelSweepCenter = mode == .levelSweep ? min(255, max(0, levelSweepCenter)) : 128
        pixelWidth = source.width
        pixelHeight = source.height
    }
}

/// Deterministic, byte-cost-bounded LRU storage for Pixel Analysis derived rasters.
///
/// A custom actor-backed cache is used instead of an unbounded view-owned dictionary so the five
/// full-resolution derived modes cannot accumulate across a long review session. The default
/// 64 MiB budget holds roughly four 2,048-square RGBA8 views and accounts for actual row stride
/// and padding.
actor AnalysisDerivedViewCache {
    nonisolated static let defaultMaximumCost = 64 * 1_024 * 1_024
    nonisolated static let defaultMaximumEntryCount = 8

    struct Metrics: Equatable, Sendable {
        let entryCount: Int
        let totalCost: Int
        let maximumCost: Int
    }

    private struct Entry {
        let image: CGImage
        let cost: Int
        var lastAccess: UInt64
    }

    private var maximumCost: Int
    private let maximumEntryCount: Int
    private var entries: [AnalysisDerivedViewCacheKey: Entry] = [:]
    private var totalCost = 0
    private var accessClock: UInt64 = 0

    init(
        maximumCost: Int = AnalysisDerivedViewCache.defaultMaximumCost,
        maximumEntryCount: Int = AnalysisDerivedViewCache.defaultMaximumEntryCount
    ) {
        self.maximumCost = max(0, maximumCost)
        self.maximumEntryCount = max(0, maximumEntryCount)
    }

    func image(for key: AnalysisDerivedViewCacheKey) -> CGImage? {
        guard var entry = entries[key] else { return nil }
        entry.lastAccess = nextAccess()
        entries[key] = entry
        return entry.image
    }

    func insert(_ image: CGImage, for key: AnalysisDerivedViewCacheKey) {
        let cost = Self.cost(of: image)
        guard maximumCost > 0,
              maximumEntryCount > 0,
              cost <= maximumCost else {
            return
        }

        if let replaced = entries.removeValue(forKey: key) {
            totalCost -= replaced.cost
        }
        makeRoom(forCost: cost)
        entries[key] = Entry(
            image: image,
            cost: cost,
            lastAccess: nextAccess()
        )
        totalCost += cost
    }

    func removeAll() {
        entries.removeAll(keepingCapacity: false)
        totalCost = 0
        accessClock = 0
    }

    func setMaximumCost(_ newMaximumCost: Int) {
        maximumCost = max(0, newMaximumCost)
        trimToLimits()
    }

    func metrics() -> Metrics {
        Metrics(
            entryCount: entries.count,
            totalCost: totalCost,
            maximumCost: maximumCost
        )
    }

    private func nextAccess() -> UInt64 {
        accessClock &+= 1
        return accessClock
    }

    private func makeRoom(forCost cost: Int) {
        while totalCost > maximumCost - cost || entries.count >= maximumEntryCount {
            guard let leastRecent = entries.min(
                by: { $0.value.lastAccess < $1.value.lastAccess }
            ) else {
                break
            }
            entries.removeValue(forKey: leastRecent.key)
            totalCost -= leastRecent.value.cost
        }
    }

    private func trimToLimits() {
        while totalCost > maximumCost || entries.count > maximumEntryCount {
            guard let leastRecent = entries.min(
                by: { $0.value.lastAccess < $1.value.lastAccess }
            ) else { break }
            entries.removeValue(forKey: leastRecent.key)
            totalCost -= leastRecent.value.cost
        }
    }

    nonisolated private static func cost(of image: CGImage) -> Int {
        let (cost, overflow) = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
        return overflow ? Int.max : cost
    }
}

/// Owns the detached render tasks that can populate the derived-view cache. Memory-pressure
/// callbacks arrive on a Dispatch source rather than the caller's task, so relying only on
/// SwiftUI task cancellation leaves those renders able to finish after an eviction.
nonisolated private final class AnalysisDerivedRenderRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [UUID: Task<CGImage?, Never>] = [:]

    func insert(_ task: Task<CGImage?, Never>) -> UUID {
        let id = UUID()
        lock.withLock { tasks[id] = task }
        return id
    }

    func remove(_ id: UUID) {
        _ = lock.withLock { tasks.removeValue(forKey: id) }
    }

    func cancelAll() {
        let pending = lock.withLock { () -> [Task<CGImage?, Never>] in
            let pending = Array(tasks.values)
            tasks.removeAll()
            return pending
        }
        for task in pending { task.cancel() }
    }
}

/// Lock-protected, tiny LRU cache of 8-bit luminance planes for Level Sweep so scrubbing
/// the brightness slider can apply a 256-byte LUT synchronously without actor or GPU hops.
nonisolated private final class AnalysisLevelSweepPlaneCache: @unchecked Sendable {
    struct Key: Hashable, Sendable {
        let sourceIdentifier: String
        let channel: AnalysisPixelChannel
        let pixelWidth: Int
        let pixelHeight: Int
        let maximumPixelSize: Int
    }

    private struct Entry {
        let plane: AnalysisLevelSweepLuminancePlane
        var lastAccess: UInt64
    }

    private let lock = NSLock()
    private let maximumEntryCount = 4
    private var entries: [Key: Entry] = [:]
    private var accessClock: UInt64 = 0

    func plane(for key: Key) -> AnalysisLevelSweepLuminancePlane? {
        lock.withLock {
            guard var entry = entries[key] else { return nil }
            accessClock &+= 1
            entry.lastAccess = accessClock
            entries[key] = entry
            return entry.plane
        }
    }

    func insert(_ plane: AnalysisLevelSweepLuminancePlane, for key: Key) {
        lock.withLock {
            if entries[key] == nil, entries.count >= maximumEntryCount,
               let leastRecent = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess }) {
                entries.removeValue(forKey: leastRecent.key)
            }
            accessClock &+= 1
            entries[key] = Entry(plane: plane, lastAccess: accessClock)
        }
    }

    func removeAll() {
        lock.withLock {
            entries.removeAll(keepingCapacity: false)
            accessClock = 0
        }
    }
}

/// Serialize GPU submissions so cancelled slider updates waiting behind a render are skipped.
private actor AnalysisDerivedRenderLane {
    func render(_ operation: @Sendable () -> CGImage?) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        return operation()
    }
}

/// Renders and caches spatially aligned Pixel Analysis views.
///
/// SwiftUI cancels its preview task whenever the source or mode changes. That cancellation is
/// explicitly forwarded into the detached utility task here; a superseded result is neither
/// published nor inserted into the cache.
nonisolated final class AnalysisDerivedViewService: Sendable {
    typealias Renderer = @Sendable (CGImage, AnalysisPixelViewMode) -> CGImage?

    static let shared = AnalysisDerivedViewService(memoryCoordinator: .shared)

    private let cache: AnalysisDerivedViewCache
    private let levelSweepPlanes = AnalysisLevelSweepPlaneCache()
    private let renderer: Renderer
    private let renderRegistry = AnalysisDerivedRenderRegistry()
    private let renderLane = AnalysisDerivedRenderLane()
    private let memoryCoordinator: ImageMemoryCoordinator?
    private let memoryRegistration: ImageMemoryCoordinator.Registration?

    init(
        maximumCost: Int = AnalysisDerivedViewCache.defaultMaximumCost,
        maximumEntryCount: Int = AnalysisDerivedViewCache.defaultMaximumEntryCount,
        memoryCoordinator: ImageMemoryCoordinator? = nil,
        renderer: @escaping Renderer = AnalysisPixelViewRenderer.render
    ) {
        cache = AnalysisDerivedViewCache(
            maximumCost: maximumCost,
            maximumEntryCount: maximumEntryCount
        )
        self.renderer = renderer
        self.memoryCoordinator = memoryCoordinator
        if let memoryCoordinator {
            memoryRegistration = memoryCoordinator.register(
                kind: .scope,
                cancelSpeculativeWork: { [renderRegistry] in
                    renderRegistry.cancelAll()
                },
                applyLimit: { [cache] limit in
                    Task { await cache.setMaximumCost(limit) }
                },
                evict: { [cache, levelSweepPlanes] in
                    levelSweepPlanes.removeAll()
                    Task { await cache.removeAll() }
                }
            )
        } else {
            memoryRegistration = nil
        }
    }

    private func levelSweepPlaneKey(for key: AnalysisDerivedViewCacheKey) -> AnalysisLevelSweepPlaneCache.Key {
        AnalysisLevelSweepPlaneCache.Key(
            sourceIdentifier: key.sourceIdentifier,
            channel: key.channel,
            pixelWidth: key.pixelWidth,
            pixelHeight: key.pixelHeight,
            maximumPixelSize: key.isInteracting ? 1024 : 2048
        )
    }

    /// Synchronously renders a Level Sweep frame from the cached 8-bit luminance plane if ready,
    /// allowing 60–120 Hz slider scrubbing with zero async scheduling or cancellation stutter.
    func fastLevelSweepImage(for key: AnalysisDerivedViewCacheKey) -> CGImage? {
        guard key.mode == .levelSweep else { return nil }
        let preferredKey = levelSweepPlaneKey(for: key)
        if let plane = levelSweepPlanes.plane(for: preferredKey) {
            return AnalysisPixelViewRenderer.renderLevelSweep(from: plane, level: key.levelSweepCenter)
        }
        // If dragging starts right after viewing the settled 2048 px image, reuse the cached
        // 2048 px plane immediately (~0.4 ms LUT) so even the very first drag tick is instant.
        if key.isInteracting {
            let settledKey = AnalysisLevelSweepPlaneCache.Key(
                sourceIdentifier: key.sourceIdentifier,
                channel: key.channel,
                pixelWidth: key.pixelWidth,
                pixelHeight: key.pixelHeight,
                maximumPixelSize: 2048
            )
            if let settledPlane = levelSweepPlanes.plane(for: settledKey) {
                return AnalysisPixelViewRenderer.renderLevelSweep(
                    from: settledPlane,
                    level: key.levelSweepCenter
                )
            }
        }
        return nil
    }

    func image(
        for key: AnalysisDerivedViewCacheKey,
        source: CGImage
    ) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        guard key.mode != .normal || key.channel != .rgb else { return source }
        if let memoryCoordinator {
            let adaptiveLimit = memoryCoordinator.adaptiveLimit(
                for: .scope,
                sourcePixelSize: CGSize(width: source.width, height: source.height),
                bytesPerPixel: max(source.bitsPerPixel / 8, 4)
            )
            await cache.setMaximumCost(adaptiveLimit)
        }
        if let cached = await cache.image(for: key) {
            return Task.isCancelled ? nil : cached
        }

        if key.mode == .levelSweep,
           let plane = levelSweepPlanes.plane(for: levelSweepPlaneKey(for: key)),
           let fast = AnalysisPixelViewRenderer.renderLevelSweep(from: plane, level: key.levelSweepCenter) {
            guard !Task.isCancelled else { return nil }
            if !key.isInteracting { await cache.insert(fast, for: key) }
            return fast
        }

        let selectedSource: CGImage
        if key.channel != .rgb, key.mode != .normal {
            let channelKey = AnalysisDerivedViewCacheKey(
                sourceIdentifier: key.sourceIdentifier, mode: .normal, source: source, channel: key.channel
            )
            guard let selected = await image(for: channelKey, source: source) else { return nil }
            selectedSource = selected
        } else {
            selectedSource = source
        }
        let mode = key.mode
        let renderer = renderer
        let renderLane = renderLane
        let levelSweepPlanes = levelSweepPlanes
        let planeKey = mode == .levelSweep ? levelSweepPlaneKey(for: key) : nil
        let renderTask = Task.detached(priority: .userInitiated) { () -> CGImage? in
            await renderLane.render {
                guard !Task.isCancelled else { return nil }
                let input: CGImage
                if key.channel != .rgb, mode == .normal {
                    guard let selected = renderer(source, key.channel.viewMode) else { return nil }
                    input = selected
                } else {
                    input = selectedSource
                }
                let rendered: CGImage?
                if mode == .levelSweep, let planeKey {
                    if let cachedPlane = levelSweepPlanes.plane(for: planeKey) {
                        rendered = AnalysisPixelViewRenderer.renderLevelSweep(
                            from: cachedPlane,
                            level: key.levelSweepCenter
                        )
                    } else if let plane = AnalysisPixelViewRenderer.makeLevelSweepLuminancePlane(
                        input,
                        maximumPixelSize: planeKey.maximumPixelSize
                    ) {
                        levelSweepPlanes.insert(plane, for: planeKey)
                        rendered = AnalysisPixelViewRenderer.renderLevelSweep(
                            from: plane,
                            level: key.levelSweepCenter
                        )
                    } else {
                        rendered = nil
                    }
                } else {
                    rendered = renderer(input, mode)
                }
                return Task.isCancelled ? nil : rendered
            }
        }
        let renderID = renderRegistry.insert(renderTask)
        defer { renderRegistry.remove(renderID) }
        let rendered = await withTaskCancellationHandler {
            await renderTask.value
        } onCancel: {
            renderTask.cancel()
        }

        guard !Task.isCancelled, let rendered else { return nil }
        if !key.isInteracting { await cache.insert(rendered, for: key) }
        return rendered
    }

    func cachedImage(for key: AnalysisDerivedViewCacheKey) async -> CGImage? {
        await cache.image(for: key)
    }

    func cacheMetrics() async -> AnalysisDerivedViewCache.Metrics {
        await cache.metrics()
    }

    func removeAllCachedImages() async {
        levelSweepPlanes.removeAll()
        await cache.removeAll()
    }
}
