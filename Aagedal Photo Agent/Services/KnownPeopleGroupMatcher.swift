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
///
/// Faces the user said are *not* a person ("negative examples") veto that person: a sampled face
/// that is at least as close to one of them as to the closest gallery photo counts against the
/// match. When
/// most sampled faces are vetoed the person is not offered at all; when any is, the match can
/// only be a suggestion.
nonisolated enum KnownPeopleGroupMatcher {
    /// One known person, with the gallery vectors that are comparable with the query space.
    struct Person: Sendable {
        let id: UUID
        let name: String
        let vectors: [[Float]]
        /// Faces the user said are not this person, in the same space.
        var negativeVectors: [[Float]] = []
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
        /// Sampled faces that look at least as much like a face the user rejected for this
        /// person as like the person's gallery.
        var vetoedFaceCount: Int = 0
        /// Clears the auto-match policy: confident, most faces agree, and no close runner-up.
        let isConfident: Bool
        /// Other people the group is nearly as close to, best first: the review queue offers
        /// them as quick other answers.
        var alternatives: [Alternative] = []

        var confidence: Float { max(0, 1 - distance) }
    }

    /// A runner-up person for a group.
    struct Alternative: Sendable, Equatable {
        let personID: UUID
        let personName: String
        let distance: Float
        var agreeingFaceCount = 0

        var confidence: Float { max(0, 1 - distance) }
    }

    /// How many of a group's faces are compared.
    static let maxSampledFaces = 7
    /// How many of a person's closest gallery photos are averaged per face.
    static let galleryNeighbors = 3
    /// Most runner-ups kept per group.
    static let maxAlternatives = 2

    /// The best person for each group, when that person is at least suggestion-worthy.
    static func bestMatches(
        groups: [Group],
        people: [Person],
        policy: KnownPeopleService.MatchPolicy,
        suggestionThreshold: Float = FaceRecognitionDefaults.knownPeopleSuggestionThreshold,
        alternativeMargin: Float = FaceRecognitionDefaults.knownPeopleAlternativeMargin
    ) -> [UUID: Match] {
        let people = people.filter { !$0.vectors.isEmpty }
        guard !people.isEmpty else { return [:] }
        var results: [UUID: Match] = [:]

        for group in groups {
            if Task.isCancelled { return [:] }
            let faces = Array(group.faceVectors.filter { !$0.isEmpty }.prefix(maxSampledFaces))
            guard !faces.isEmpty else { continue }

            var scored: [(person: Person, distance: Float, agreeing: Int, vetoed: Int)] = []
            for person in people where !group.rejectedPersonIDs.contains(person.id) {
                var perFace: [Float] = []
                var vetoed = 0
                for face in faces {
                    guard let distance = neighborDistance(from: face, to: person.vectors) else { continue }
                    perFace.append(distance)
                    // Closer to a rejected face than to any gallery photo.
                    if let negative = nearestDistance(from: face, to: person.negativeVectors),
                       let nearestGallery = nearestDistance(from: face, to: person.vectors),
                       negative <= nearestGallery {
                        vetoed += 1
                    }
                }
                guard !perFace.isEmpty else { continue }
                // Most of the group looks like faces the user already said are not this person.
                guard vetoed * 2 <= perFace.count else { continue }
                let distance = median(perFace)
                guard distance < suggestionThreshold else { continue }
                let agreeing = perFace.filter { $0 < policy.threshold }.count
                scored.append((person, distance, agreeing, vetoed))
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
                && best.vetoed == 0

            // Runner-ups only count as close when they are nearly as good as the best.
            let alternatives = scored.dropFirst()
                .prefix { $0.distance - best.distance <= alternativeMargin }
                .prefix(maxAlternatives)
                .map {
                    Alternative(personID: $0.person.id, personName: $0.person.name, distance: $0.distance,
                                agreeingFaceCount: $0.agreeing)
                }

            results[group.id] = Match(
                groupID: group.id, personID: best.person.id, personName: best.person.name,
                distance: best.distance, sampledFaceCount: sampled,
                agreeingFaceCount: best.agreeing, vetoedFaceCount: best.vetoed, isConfident: confident,
                alternatives: Array(alternatives)
            )
        }
        return results
    }

    /// Puts the folder's own people (the match's team sheets, the mission's people) ahead of
    /// everyone else in Known People: when a group's best match is someone else and one of them is
    /// a close runner-up, the group is asked about them first, with the best match kept as the
    /// first runner-up. Such a group is never named on its own: the face alone said otherwise.
    static func preferring(_ matches: [UUID: Match],
                           isPrioritized: (_ personID: UUID, _ name: String) -> Bool) -> [UUID: Match] {
        matches.mapValues { match in
            guard !isPrioritized(match.personID, match.personName),
                  let preferred = match.alternatives.first(where: { isPrioritized($0.personID, $0.personName) })
            else { return match }
            let demoted = Alternative(personID: match.personID, personName: match.personName,
                                      distance: match.distance, agreeingFaceCount: match.agreeingFaceCount)
            return Match(
                groupID: match.groupID, personID: preferred.personID, personName: preferred.personName,
                distance: preferred.distance, sampledFaceCount: match.sampledFaceCount,
                agreeingFaceCount: preferred.agreeingFaceCount, isConfident: false,
                alternatives: [demoted] + match.alternatives.filter { $0.personID != preferred.personID }
            )
        }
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
    /// the person when there is one. A suggestion's runner-up people point at their groups too.
    ///
    /// - Parameter existingGroupByPerson: groups in the folder already identified as a person.
    /// - Parameter isPrioritized: the folder's own people, whose questions come first.
    static func plan(matches: [UUID: Match], existingGroupByPerson: [UUID: UUID],
                     isPrioritized: (_ personID: UUID, _ name: String) -> Bool = { _, _ in false }) -> Plan {
        var plan = Plan()
        let byPerson = Dictionary(grouping: matches.values, by: \.personID)
        let people = byPerson.keys.sorted(by: { $0.uuidString < $1.uuidString })
        func candidates(_ personID: UUID) -> [Match] {
            (byPerson[personID] ?? []).sorted {
                ($0.distance, $0.groupID.uuidString) < ($1.distance, $1.groupID.uuidString)
            }
        }

        // First every person's group, so that suggestions and their runner-ups can point at it.
        var targetByPerson = existingGroupByPerson
        var autoNamedGroupIDs = Set<UUID>()
        for personID in people where targetByPerson[personID] == nil {
            guard let match = candidates(personID).first(where: \.isConfident) else { continue }
            plan.autoNames.append(match)
            targetByPerson[personID] = match.groupID
            autoNamedGroupIDs.insert(match.groupID)
        }

        for personID in people {
            for match in candidates(personID) where !autoNamedGroupIDs.contains(match.groupID) {
                plan.suggestions.append(KnownPersonSuggestion(
                    groupID: match.groupID, personID: match.personID, personName: match.personName,
                    confidence: match.confidence, sampledFaceCount: match.sampledFaceCount,
                    matchedFaceCount: match.agreeingFaceCount, targetGroupID: targetByPerson[personID],
                    alternatives: match.alternatives.map {
                        KnownPersonSuggestion.Alternative(
                            personID: $0.personID, personName: $0.personName,
                            confidence: $0.confidence, targetGroupID: targetByPerson[$0.personID]
                        )
                    }
                ))
            }
        }
        let prioritizedPeople = Set(plan.suggestions
            .filter { isPrioritized($0.personID, $0.personName) }.map(\.personID))
        plan.suggestions.sort {
            let (lhsFirst, rhsFirst) = (prioritizedPeople.contains($0.personID), prioritizedPeople.contains($1.personID))
            return lhsFirst != rhsFirst ? lhsFirst : $0.confidence > $1.confidence
        }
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

    /// Cosine distance from `query` to the closest vector in `vectors`, or nil when none compare.
    static func nearestDistance(from query: [Float], to vectors: [[Float]]) -> Float? {
        var best: Float?
        for vector in vectors where vector.count == query.count {
            var dot: Float = 0
            vDSP_dotpr(query, 1, vector, 1, &dot, vDSP_Length(query.count))
            let distance = max(0, min(2, 1 - dot))
            if distance < best ?? .infinity { best = distance }
        }
        return best
    }

    static func median(_ values: [Float]) -> Float {
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }
}
