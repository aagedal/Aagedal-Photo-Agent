import CoreGraphics
import CoreImage
import Foundation

/// Cleans SAM's 256×256 logit grid before it is upsampled and edge-refined. Where SAM is unsure,
/// its logits hover around zero with a patch-sized texture from the image encoder, which thresholds
/// into blotches, pinholes and stray islands. Cleanup gently smooths that texture, keeps only the
/// prompted regions, and fills small enclosed holes.
nonisolated enum SAM2MatteCleanup {
    /// Gentle Gaussian sigma in logit cells: removes single-cell patch jitter without rounding
    /// off corners or erasing thin edges before the Oklab Guided Filter runs.
    static let smoothingSigma: Float = 0.5
    /// Enclosed holes smaller than this fraction of the frame are filled.
    static let maximumHoleFraction = 0.01
    /// Logit magnitude written into removed islands and filled holes: enough to clear the
    /// upsampler's [-1, 1] edge band without overwriting real edges with a hard step.
    static let settledLogit: Float = 2

    static func cleaned(_ logits: [Float], points: [AIMaskPromptPoint], box: CGRect? = nil) -> [Float] {
        let side = SAM2LowResolutionMask.side
        guard logits.count == side * side else { return logits }
        var result = smoothed(logits, side: side)
        var inside = result.map { $0 > 0 }

        // Keep every component under a positive click AND every component overlapping the dragged
        // prompt box (so adding a second object then subtracting from the boxed object preserves
        // the original boxed region). If none match, keep all.
        let islands = components(of: inside, side: side)
        var kept = Set<Int>()
        for point in points where point.isPositive {
            let label = islands.labels[cell(point.y, side) * side + cell(point.x, side)]
            if label >= 0 { kept.insert(label) }
        }
        if let box {
            let minX = cell(box.minX, side)
            let maxX = cell(box.maxX, side)
            let minY = cell(box.minY, side)
            let maxY = cell(box.maxY, side)
            for row in minY...maxY {
                for column in minX...maxX {
                    let label = islands.labels[row * side + column]
                    if label >= 0 { kept.insert(label) }
                }
            }
        }
        if !kept.isEmpty {
            for index in inside.indices where inside[index] && !kept.contains(islands.labels[index]) {
                inside[index] = false
                result[index] = min(result[index], -settledLogit)
            }
        }

        // Fill holes: background components that are small and do not touch the frame edge.
        let holes = components(of: inside.map { !$0 }, side: side)
        let maximumHole = Int(Double(side * side) * maximumHoleFraction)
        for index in inside.indices where !inside[index] {
            let label = holes.labels[index]
            if !holes.touchesEdge[label], holes.sizes[label] < maximumHole {
                result[index] = max(result[index], settledLogit)
            }
        }
        return result
    }

    private static func cell(_ coordinate: Double, _ side: Int) -> Int {
        min(max(Int(coordinate * Double(side)), 0), side - 1)
    }

    /// Separable Gaussian blur with clamped edges.
    static func smoothed(_ values: [Float], side: Int) -> [Float] {
        let radius = Int((smoothingSigma * 3).rounded(.up))
        var kernel = (-radius...radius).map { exp(-Float($0 * $0) / (2 * smoothingSigma * smoothingSigma)) }
        let total = kernel.reduce(0, +)
        kernel = kernel.map { $0 / total }

        var horizontal = [Float](repeating: 0, count: values.count)
        for y in 0..<side {
            for x in 0..<side {
                var sum: Float = 0
                for offset in -radius...radius {
                    sum += values[y * side + min(max(x + offset, 0), side - 1)] * kernel[offset + radius]
                }
                horizontal[y * side + x] = sum
            }
        }
        var result = [Float](repeating: 0, count: values.count)
        for y in 0..<side {
            for x in 0..<side {
                var sum: Float = 0
                for offset in -radius...radius {
                    sum += horizontal[min(max(y + offset, 0), side - 1) * side + x] * kernel[offset + radius]
                }
                result[y * side + x] = sum
            }
        }
        return result
    }

    struct Components {
        /// Component per cell, or -1 for cells outside `mask`.
        var labels: [Int]
        var sizes: [Int]
        var touchesEdge: [Bool]
    }

    /// 4-connected components of the true cells.
    static func components(of mask: [Bool], side: Int) -> Components {
        var labels = [Int](repeating: -1, count: mask.count)
        var sizes: [Int] = []
        var touchesEdge: [Bool] = []
        var stack: [Int] = []
        for seed in mask.indices where mask[seed] && labels[seed] < 0 {
            let label = sizes.count
            var size = 0
            var edge = false
            labels[seed] = label
            stack.append(seed)
            while let index = stack.popLast() {
                size += 1
                let x = index % side
                let y = index / side
                if x == 0 || y == 0 || x == side - 1 || y == side - 1 { edge = true }
                for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                    let nx = x + dx
                    let ny = y + dy
                    guard nx >= 0, ny >= 0, nx < side, ny < side else { continue }
                    let neighbour = ny * side + nx
                    if mask[neighbour], labels[neighbour] < 0 {
                        labels[neighbour] = label
                        stack.append(neighbour)
                    }
                }
            }
            sizes.append(size)
            touchesEdge.append(edge)
        }
        return Components(labels: labels, sizes: sizes, touchesEdge: touchesEdge)
    }
}

/// Accumulated SAM logits per point prefix for the most recent image (weak, like the encoder
/// cache), so extending a selection by one click, or dragging that click, reruns only the last
/// step. Bounded; a different photo, box, target or size simply misses.
nonisolated final class SAMAccumulationCache: @unchecked Sendable {
    static let shared = SAMAccumulationCache()
    private static let capacity = 96

    private struct Key: Hashable {
        var points: [AIMaskPromptPoint]
        var box: AIMaskPromptBox?
        var target: AIMaskTarget
        var size: AIMaskSelectionSize
    }

    private let lock = NSLock()
    private weak var image: CIImage?
    private var entries: [Key: [Float]] = [:]
    private var order: [Key] = []
    private var pressureRegistration: ImageMemoryCoordinator.Registration?

    private init(memoryCoordinator: ImageMemoryCoordinator = .shared) {
        pressureRegistration = memoryCoordinator.registerPressureEviction(level: .warning) { [weak self] in
            self?.clear()
        }
    }

    func clear() {
        lock.withLock {
            image = nil
            entries.removeAll()
            order.removeAll()
        }
    }

    func logits(
        for image: CIImage,
        points: [AIMaskPromptPoint],
        box: AIMaskPromptBox? = nil,
        target: AIMaskTarget,
        size: AIMaskSelectionSize
    ) -> [Float]? {
        lock.withLock {
            guard self.image === image else {
                if self.image == nil {
                    entries.removeAll()
                    order.removeAll()
                }
                return nil
            }
            return entries[Key(points: points, box: box, target: target, size: size)]
        }
    }

    func store(
        _ logits: [Float],
        for image: CIImage,
        points: [AIMaskPromptPoint],
        box: AIMaskPromptBox? = nil,
        target: AIMaskTarget,
        size: AIMaskSelectionSize
    ) {
        lock.withLock {
            if self.image !== image {
                self.image = image
                entries = [:]
                order = []
            }
            let key = Key(points: points, box: box, target: target, size: size)
            if entries.updateValue(logits, forKey: key) == nil { order.append(key) }
            while order.count > Self.capacity {
                entries[order.removeFirst()] = nil
            }
        }
    }
}
