import Foundation
import Accelerate

/// Matches whole face groups against Known People, and decides which matches may name a group
/// on their own and which only become suggestions.
///
/// Known People only **labels** groups. It never merges groups: clustering already decided
/// that two groups look like different people, and a match against a gallery is weaker evidence
/// than that. When several groups match one person, only the best one is named automatically;
/// the others are offered in the review queue.
///
/// Scoring is deliberately stricter than "the closest gallery photo to the group's thumbnail":
/// - several of the group's best faces are compared, not one;
/// - each face is compared with the average of its closest few gallery photos, so one bad
///   gallery photo cannot carry a match on its own;
/// - the group's distance is the median over those faces, and most of them must agree.
nonisolated enum KnownPeopleGroupMatcher {
    /// One known person, with the gallery vectors that are comparable with the query space.
    struct Person: Sendable {
        let id: UUID
        let name: String
        let vectors: [[Float]]
    }

    /// One face group to match. `faceVectors` should already be the group's best faces.
    struct Group: Sendable {
        let id: UUID
        let faceVectors: [[Float]]
        /// People the user said this group is not.
        var rejectedPersonIDs: Set<UUID> = []
    }

    struct Match: Sendable, Equatable {
        let groupID: UUID
        let personID: UUID
        let personName: String
        /// Median, over the sampled faces, of the mean distance to the closest gallery photos.
        let distance: Float
        let sampledFaceCount: Int
        /// Sampled faces whose own distance is inside the match threshold.
        let agreeingFaceCount: Int
        /// Clears the auto-match policy: confident, most faces agree, and no close runner-up.
        let isConfident: Bool

        var confidence: Float { max(0, 1 - distance) }
    }

    /// How many of a group's faces are compared.
    static let maxSampledFaces = 7
    /// How many of a person's closest gallery photos are averaged per face.
    static let galleryNeighbors = 3

    /// The best person for each group, when that person is at least suggestion-worthy.
    static func bestMatches(
        groups: [Group],
        people: [Person],
        policy: KnownPeopleService.MatchPolicy,
        suggestionThreshold: Float = FaceRecognitionDefaults.knownPeopleSuggestionThreshold
    ) -> [UUID: Match] {
        let people = people.filter { !$0.vectors.isEmpty }
        guard !people.isEmpty else { return [:] }
        var results: [UUID: Match] = [:]

        for group in groups {
            if Task.isCancelled { return [:] }
            let faces = Array(group.faceVectors.filter { !$0.isEmpty }.prefix(maxSampledFaces))
            guard !faces.isEmpty else { continue }

            var scored: [(person: Person, distance: Float, agreeing: Int)] = []
            for person in people where !group.rejectedPersonIDs.contains(person.id) {
                let perFace = faces.compactMap { neighborDistance(from: $0, to: person.vectors) }
                guard !perFace.isEmpty else { continue }
                let distance = median(perFace)
                guard distance < suggestionThreshold else { continue }
                let agreeing = perFace.filter { $0 < policy.threshold }.count
                scored.append((person, distance, agreeing))
            }
            scored.sort { ($0.distance, $0.person.name) < ($1.distance, $1.person.name) }
            guard let best = scored.first else { continue }

            let sampled = faces.count
            let confidence = max(0, 1 - best.distance)
            let majority = best.agreeing * 2 > sampled
            let clearOfRunnerUp = scored.dropFirst().first.map {
                (1 - best.distance) - (1 - $0.distance) >= policy.minConfidenceGap
            } ?? true
            let confident = best.distance < policy.threshold
                && confidence >= policy.minConfidence
                && majority
                && clearOfRunnerUp

            results[group.id] = Match(
                groupID: group.id, personID: best.person.id, personName: best.person.name,
                distance: best.distance, sampledFaceCount: sampled,
                agreeingFaceCount: best.agreeing, isConfident: confident
            )
        }
        return results
    }

    /// What to do with a set of matches in one folder.
    struct Plan: Equatable {
        /// Groups to name now. At most one group per person.
        var autoNames: [Match] = []
        /// Everything else worth asking about.
        var suggestions: [KnownPersonSuggestion] = []
    }

    /// Names the best confident group of each person, unless the folder already has a group for
    /// that person; every other match becomes a suggestion, pointing at the group that carries
    /// the person when there is one.
    ///
    /// - Parameter existingGroupByPerson: groups in the folder already identified as a person.
    static func plan(matches: [UUID: Match], existingGroupByPerson: [UUID: UUID]) -> Plan {
        var plan = Plan()
        let byPerson = Dictionary(grouping: matches.values, by: \.personID)
        for personID in byPerson.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            let candidates = (byPerson[personID] ?? []).sorted {
                ($0.distance, $0.groupID.uuidString) < ($1.distance, $1.groupID.uuidString)
            }
            var target = existingGroupByPerson[personID]
            for match in candidates {
                if target == nil, match.isConfident {
                    plan.autoNames.append(match)
                    target = match.groupID
                    continue
                }
                plan.suggestions.append(KnownPersonSuggestion(
                    groupID: match.groupID, personID: match.personID, personName: match.personName,
                    confidence: match.confidence, sampledFaceCount: match.sampledFaceCount,
                    matchedFaceCount: match.agreeingFaceCount, targetGroupID: target
                ))
            }
        }
        plan.suggestions.sort { $0.confidence > $1.confidence }
        return plan
    }

    // MARK: - Helpers

    /// Mean cosine distance from `query` to its `galleryNeighbors` closest gallery vectors.
    static func neighborDistance(from query: [Float], to gallery: [[Float]]) -> Float? {
        var closest: [Float] = []
        closest.reserveCapacity(galleryNeighbors + 1)
        for vector in gallery where vector.count == query.count {
            var dot: Float = 0
            vDSP_dotpr(query, 1, vector, 1, &dot, vDSP_Length(query.count))
            let distance = max(0, min(2, 1 - dot))
            if closest.count < galleryNeighbors {
                closest.append(distance)
                closest.sort()
            } else if let last = closest.last, distance < last {
                closest[closest.count - 1] = distance
                closest.sort()
            }
        }
        guard !closest.isEmpty else { return nil }
        return closest.reduce(0, +) / Float(closest.count)
    }

    static func median(_ values: [Float]) -> Float {
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }
}
