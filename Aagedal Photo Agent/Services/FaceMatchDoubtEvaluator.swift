import Foundation
import Accelerate

/// Why a face's place in its group deserves a second look.
nonisolated enum FaceMatchDoubt: Equatable, Sendable {
    /// The face only loosely resembles the other faces in its group.
    case weakResemblance
    /// The face resembles another named person more than the group it is in.
    case closerTo(name: String, groupID: UUID)
    /// A face left on its own (unmatched) that would fit one or two named people.
    case couldBe([Candidate])

    struct Candidate: Equatable, Sendable {
        let name: String
        let groupID: UUID
    }

    var explanation: String {
        switch self {
        case .weakResemblance:
            String(localized: "Uncertain match: this face only loosely resembles the others in the group.")
        case .closerTo(let name, _):
            String(localized: "Uncertain match: this face looks more like \(name).")
        case .couldBe(let candidates):
            switch candidates.count {
            case 1: String(localized: "Unmatched face that looks like \(candidates[0].name).")
            default: String(localized: "Unmatched face that looks like \(candidates.map(\.name).formatted(.list(type: .or))).")
            }
        }
    }
}

/// Finds faces whose group membership is borderline, from the embeddings already stored by the
/// scan. Uses the same average cosine distance as clustering, so "uncertain" means "close to not
/// having been grouped here". It is a hint about resemblance, not a probability of being right.
nonisolated enum FaceMatchDoubtEvaluator {
    static func evaluate(
        groups: [FaceGroup],
        faces: [DetectedFace],
        weakDistance: Float = FaceRecognitionDefaults.uncertainMatchDistance,
        matchDistance: Float = FaceRecognitionDefaults.clusteringThreshold,
        vector: (DetectedFace) -> [Float]? = { EmbeddingCodec.decode($0.featurePrintData) }
    ) -> [UUID: FaceMatchDoubt] {
        struct Member { let face: DetectedFace; let vector: [Float] }
        struct Entry {
            let group: FaceGroup; let nameKey: String; let members: [Member]; let sum: [Float]
            let photos: Set<String>
        }

        func dot(_ a: [Float], _ b: [Float]) -> Float {
            var result: Float = 0
            vDSP_dotpr(a, 1, b, 1, &result, vDSP_Length(a.count))
            return result
        }

        let facesByID = Dictionary(faces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var dimension: Int?
        var singles: [(group: FaceGroup, member: Member)] = []
        let entries: [Entry] = groups.compactMap { group in
            var members: [Member] = []
            var sum: [Float] = []
            for faceID in group.faceIDs {
                guard let face = facesByID[faceID], let v = vector(face), !v.isEmpty,
                      v.count == dimension ?? v.count else { continue }
                dimension = v.count
                if sum.isEmpty { sum = v } else { vDSP.add(sum, v, result: &sum) }
                members.append(Member(face: face, vector: v))
            }
            let key = (group.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if group.faceIDs.count == 1, members.count == 1, key.isEmpty, group.userCreated != true {
                singles.append((group, members[0]))
            }
            guard members.count > 1 else {
                // A named single face can still be someone a stray face looks like.
                guard !key.isEmpty, members.count == 1 else { return nil }
                return Entry(group: group, nameKey: key, members: members, sum: sum,
                             photos: [members[0].face.photoKey])
            }
            return Entry(group: group, nameKey: key, members: members, sum: sum,
                         photos: Set(members.map(\.face.photoKey)))
        }

        let named = entries.filter { !$0.nameKey.isEmpty }
        /// Whether `face` may be offered a move into `other`.
        func mayJoin(_ face: DetectedFace, _ other: Entry) -> Bool {
            !face.hasRejected(other.group.id) && !other.photos.contains(face.photoKey)
        }

        var doubts: [UUID: FaceMatchDoubt] = [:]
        for entry in entries where entry.members.count > 1 {
            if Task.isCancelled { return [:] }
            for member in entry.members where member.face.confirmedGroupID != entry.group.id {
                let v = member.vector
                // Average over the *other* members: take the face itself out of the sum.
                let own = 1 - (dot(v, entry.sum) - dot(v, v)) / Float(entry.members.count - 1)

                var closest: (name: String, groupID: UUID, distance: Float)?
                if !entry.nameKey.isEmpty {
                    for other in named where other.nameKey != entry.nameKey && mayJoin(member.face, other) {
                        let distance = 1 - dot(v, other.sum) / Float(other.members.count)
                        if distance < own, distance < closest?.distance ?? .infinity {
                            closest = (other.group.name ?? "", other.group.id, distance)
                        }
                    }
                }
                // Two very distant averages say nothing about who it is — only name the other
                // person when the face would have been accepted into their group.
                if let closest, closest.distance < matchDistance {
                    doubts[member.face.id] = .closerTo(name: closest.name, groupID: closest.groupID)
                } else if own >= weakDistance {
                    doubts[member.face.id] = .weakResemblance
                }
            }
        }

        // Unmatched faces that would fit a named person: left out because of a near tie, the
        // once-per-photo rule, or because the name came later. Offer the closest one or two.
        for single in singles where single.member.face.confirmedGroupID != single.group.id {
            if Task.isCancelled { return [:] }
            let v = single.member.vector
            var candidates: [(candidate: FaceMatchDoubt.Candidate, distance: Float)] = []
            var seenNames = Set<String>()
            let scored = named.compactMap { other -> (Entry, Float)? in
                guard mayJoin(single.member.face, other) else { return nil }
                let distance = 1 - dot(v, other.sum) / Float(other.members.count)
                return distance < matchDistance ? (other, distance) : nil
            }.sorted { $0.1 < $1.1 }
            for (other, distance) in scored where seenNames.insert(other.nameKey).inserted {
                candidates.append((.init(name: other.group.name ?? "", groupID: other.group.id), distance))
                if candidates.count == 2 { break }
            }
            if !candidates.isEmpty {
                doubts[single.member.face.id] = .couldBe(candidates.map(\.candidate))
            }
        }
        return doubts
    }
}
