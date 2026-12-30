import Foundation
import Accelerate

/// Why a face's place in its group deserves a second look.
nonisolated enum FaceMatchDoubt: Equatable, Sendable {
    /// The face only loosely resembles the other faces in its group.
    case weakResemblance
    /// The face resembles another named person more than the group it is in.
    case closerTo(name: String)

    var explanation: String {
        switch self {
        case .weakResemblance:
            "Uncertain match: this face only loosely resembles the others in the group."
        case .closerTo(let name):
            "Uncertain match: this face looks more like \(name)."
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
        vector: (DetectedFace) -> [Float]? = { EmbeddingCodec.decode($0.featurePrintData) }
    ) -> [UUID: FaceMatchDoubt] {
        struct Member { let face: DetectedFace; let vector: [Float] }
        struct Entry { let group: FaceGroup; let nameKey: String; let members: [Member]; let sum: [Float] }

        func dot(_ a: [Float], _ b: [Float]) -> Float {
            var result: Float = 0
            vDSP_dotpr(a, 1, b, 1, &result, vDSP_Length(a.count))
            return result
        }

        let facesByID = Dictionary(faces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var dimension: Int?
        let entries: [Entry] = groups.compactMap { group in
            guard group.faceIDs.count > 1 else { return nil }
            var members: [Member] = []
            var sum: [Float] = []
            for faceID in group.faceIDs {
                guard let face = facesByID[faceID], let v = vector(face), !v.isEmpty,
                      v.count == dimension ?? v.count else { continue }
                dimension = v.count
                if sum.isEmpty { sum = v } else { vDSP.add(sum, v, result: &sum) }
                members.append(Member(face: face, vector: v))
            }
            guard members.count > 1 else { return nil }
            let key = (group.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return Entry(group: group, nameKey: key, members: members, sum: sum)
        }

        let named = entries.filter { !$0.nameKey.isEmpty }
        var doubts: [UUID: FaceMatchDoubt] = [:]
        for entry in entries {
            if Task.isCancelled { return [:] }
            for member in entry.members where member.face.confirmedGroupID != entry.group.id {
                let v = member.vector
                // Average over the *other* members: take the face itself out of the sum.
                let own = 1 - (dot(v, entry.sum) - dot(v, v)) / Float(entry.members.count - 1)

                var closest: (name: String, distance: Float)?
                if !entry.nameKey.isEmpty {
                    for other in named where other.nameKey != entry.nameKey {
                        let distance = 1 - dot(v, other.sum) / Float(other.members.count)
                        if distance < own, distance < closest?.distance ?? .infinity {
                            closest = (other.group.name ?? "", distance)
                        }
                    }
                }
                // Two very distant averages say nothing about who it is — only name the other
                // person when the face would have been accepted into their group.
                if let closest, closest.distance < FaceRecognitionDefaults.clusteringThreshold {
                    doubts[member.face.id] = .closerTo(name: closest.name)
                } else if own >= weakDistance {
                    doubts[member.face.id] = .weakResemblance
                }
            }
        }
        return doubts
    }
}
