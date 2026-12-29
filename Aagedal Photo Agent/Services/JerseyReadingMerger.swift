import CoreGraphics
import Foundation

/// A jersey number read in a photo that already has face data, with the face it sits under.
nonisolated struct JerseyReading: Sendable {
    var raw: JerseyDetectionService.RawNumber
    var faceID: UUID?
}

/// Adds jersey readings to existing face data. Strictly additive: faces, groups, names and every
/// number already there (with its confirm/reject/correction decisions) stay exactly as they were.
nonisolated enum JerseyReadingMerger {
    /// Attach each number to the nearest face whose estimated torso contains it. A face keeps its
    /// most confident number; the others stay standalone, because torsos overlap in group shots.
    static func associate(
        _ raws: [JerseyDetectionService.RawNumber], faces: [DetectedFace], imageSize: CGSize
    ) -> [JerseyReading] {
        let clothing = ClothingFeatureService()
        let torsos = faces.map { clothing.estimateTorsoRect(from: $0.faceRect, imageSize: imageSize) }
        var readings = raws.map { JerseyReading(raw: $0, faceID: nil) }
        var bestReading: [Int: Int] = [:]
        for (index, raw) in raws.enumerated() {
            guard let face = nearestTorso(to: raw.box, in: torsos) else { continue }
            if let current = bestReading[face], raws[current].confidence >= raw.confidence { continue }
            bestReading[face] = index
        }
        for (face, index) in bestReading { readings[index].faceID = faces[face].id }
        return readings
    }

    static func nearestTorso(to box: CGRect, in torsos: [CGRect?]) -> Int? {
        let center = CGPoint(x: box.midX, y: box.midY)
        var best: (index: Int, distance: CGFloat)?
        for (index, torso) in torsos.enumerated() {
            guard let torso, torso.contains(center) else { continue }
            let distance = hypot(torso.midX - center.x, torso.midY - center.y)
            if distance < best?.distance ?? .greatestFiniteMagnitude { best = (index, distance) }
        }
        return best?.index
    }

    static func merge(_ readings: [URL: [JerseyReading]], into data: inout FolderFaceData) {
        var numbers = data.numberDetections ?? []
        var knownBoxes: [String: [CGRect]] = [:]
        for number in numbers {
            knownBoxes[number.imageURL.standardizedFileURL.path, default: []].append(number.boundingBox)
        }
        for face in data.faces where face.jerseyNumber != nil {
            guard let box = face.jerseyNumberBox else { continue }
            knownBoxes[face.imageURL.standardizedFileURL.path, default: []].append(box)
        }
        let numberedFaces = Set(numbers.compactMap(\.associatedFaceID))
        let faceIndex = Dictionary(data.faces.indices.map { (data.faces[$0].id, $0) }, uniquingKeysWith: { a, _ in a })

        for (url, photoReadings) in readings.sorted(by: { $0.key.path < $1.key.path }) {
            let known = knownBoxes[url.standardizedFileURL.path] ?? []
            for reading in photoReadings where !known.contains(where: { overlaps($0, reading.raw.box) }) {
                let raw = reading.raw
                if let faceID = reading.faceID, let index = faceIndex[faceID],
                   data.faces[index].jerseyNumber == nil, !numberedFaces.contains(faceID) {
                    data.faces[index].jerseyNumber = raw.value
                    data.faces[index].numberConfidence = raw.confidence
                    data.faces[index].jerseyNumberBox = raw.box
                    data.faces[index].jerseyColorRGB = raw.color
                } else {
                    numbers.append(NumberDetection(
                        imageURL: url, number: raw.value, numberConfidence: raw.confidence,
                        boundingBox: raw.box, jerseyColorRGB: raw.color
                    ))
                }
            }
        }
        data.numberDetections = numbers
    }

    private static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        let shared = a.intersection(b)
        guard !shared.isNull else { return false }
        let area = shared.width * shared.height
        return area > 0.3 * (a.width * a.height + b.width * b.height - area)
    }
}
