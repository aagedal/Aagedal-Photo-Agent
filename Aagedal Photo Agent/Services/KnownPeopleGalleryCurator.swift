import Foundation
import Accelerate

/// Keeps Known People galleries clean. A gallery photo of the wrong person makes every later
/// folder more likely to match strangers, so photos are chosen with care when added, and
/// photos already in a gallery that don't look like the rest are pointed out.
nonisolated enum KnownPeopleGalleryCurator {
    struct Candidate: Sendable {
        let id: UUID
        let vector: [Float]
        let quality: Float
        /// The user vouched for this face in its group.
        let isConfirmed: Bool
        /// The face is marked as an uncertain match in its group.
        let isDoubtful: Bool
    }

    /// The candidates to add to a gallery: leaves out uncertain faces and faces that don't look
    /// like the rest of the group (unless the user vouched for them), then keeps at most
    /// `maxNew`, choosing the ones that differ most from the gallery and from each other, so
    /// the gallery covers more angles and lighting instead of piling up near-duplicates.
    ///
    /// Returns ids in the order chosen. Never empty when `candidates` isn't: if every face was
    /// left out, the best-quality one is kept.
    static func selectForEnrollment(
        _ candidates: [Candidate],
        existing: [[Float]],
        maxNew: Int = FaceRecognitionDefaults.knownPeopleMaxNewExamplesPerAdd,
        outlierDistance: Float = FaceRecognitionDefaults.uncertainMatchDistance
    ) -> [UUID] {
        let usable = candidates.filter { !$0.vector.isEmpty }
        guard !usable.isEmpty, maxNew > 0 else { return [] }

        var kept = usable.filter { $0.isConfirmed || !$0.isDoubtful }
        if kept.count >= 3 {
            let sum = vectorSum(kept.map(\.vector))
            kept = kept.filter { candidate in
                guard !candidate.isConfirmed else { return true }
                let others = Float(kept.count - 1)
                let ownDot = dot(candidate.vector, candidate.vector)
                let averageDistance = 1 - (dot(candidate.vector, sum) - ownDot) / others
                return averageDistance < outlierDistance
            }
        }
        if kept.isEmpty, let best = usable.max(by: { $0.quality < $1.quality }) {
            kept = [best]
        }
        guard kept.count > maxNew else {
            return kept.sorted { $0.quality > $1.quality }.map(\.id)
        }

        // Farthest-point selection, weighted toward sharper faces.
        var selectedVectors = existing
        var remaining = kept
        var chosen: [UUID] = []
        if selectedVectors.isEmpty, let seedIndex = remaining.indices.max(by: { remaining[$0].quality < remaining[$1].quality }) {
            let seed = remaining.remove(at: seedIndex)
            chosen.append(seed.id)
            selectedVectors.append(seed.vector)
        }
        var nearest = remaining.map { candidate in
            selectedVectors.map { 1 - dot(candidate.vector, $0) }.min() ?? 2
        }
        while chosen.count < maxNew, !remaining.isEmpty {
            var bestIndex = 0
            var bestScore = -Float.infinity
            for index in remaining.indices {
                let score = nearest[index] * (0.5 + max(0, min(1, remaining[index].quality)))
                if score > bestScore { bestScore = score; bestIndex = index }
            }
            let pick = remaining.remove(at: bestIndex)
            nearest.remove(at: bestIndex)
            chosen.append(pick.id)
            for index in remaining.indices {
                nearest[index] = min(nearest[index], 1 - dot(remaining[index].vector, pick.vector))
            }
        }
        return chosen
    }

    /// Gallery photos that don't look like the rest of the person's gallery: their average
    /// distance to the other comparable photos is at least `threshold`. Needs at least four
    /// comparable photos, since "the rest" means little below that.
    static func outlierEmbeddingIDs(
        of person: KnownPerson,
        threshold: Float = FaceRecognitionDefaults.knownPeopleGalleryOutlierDistance,
        queryProvenance: FaceEmbeddingProvenance = .current
    ) -> Set<UUID> {
        let examples: [(id: UUID, vector: [Float])] = person.embeddings.compactMap { embedding in
            if let provenance = embedding.provenance {
                guard provenance == queryProvenance else { return nil }
            } else if queryProvenance != .current || FaceRecognitionDefaults.embeddingVersion != 3 {
                return nil
            }
            guard let vector = EmbeddingCodec.decode(embedding.featurePrintData), !vector.isEmpty else { return nil }
            return (embedding.id, vector)
        }
        let dimension = examples.first?.vector.count ?? 0
        let comparable = examples.filter { $0.vector.count == dimension }
        guard comparable.count >= 4 else { return [] }
        let sum = vectorSum(comparable.map(\.vector))
        let others = Float(comparable.count - 1)
        return Set(comparable.compactMap { example in
            let averageDistance = 1 - (dot(example.vector, sum) - dot(example.vector, example.vector)) / others
            return averageDistance >= threshold ? example.id : nil
        })
    }

    // MARK: - Helpers

    private static func dot(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var result: Float = 0
        vDSP_dotpr(a, 1, b, 1, &result, vDSP_Length(a.count))
        return result
    }

    private static func vectorSum(_ vectors: [[Float]]) -> [Float] {
        guard var sum = vectors.first else { return [] }
        for vector in vectors.dropFirst() where vector.count == sum.count {
            vDSP.add(sum, vector, result: &sum)
        }
        return sum
    }
}
