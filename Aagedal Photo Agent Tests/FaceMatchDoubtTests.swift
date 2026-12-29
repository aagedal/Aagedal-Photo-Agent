import CoreGraphics
import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite struct FaceMatchDoubtTests {
    /// Unit vector at `degrees` in a plane: cosine distance between two is 1 - cos(difference).
    private func face(_ degrees: Double, confirmedIn groupID: UUID? = nil) -> DetectedFace {
        let r = degrees * .pi / 180
        var face = DetectedFace(
            id: UUID(), imageURL: URL(fileURLWithPath: "/tmp/\(UUID().uuidString).jpg"),
            faceRect: .zero,
            featurePrintData: EmbeddingCodec.encode([Float(cos(r)), Float(sin(r))]),
            detectedAt: .now
        )
        face.confirmedGroupID = groupID
        return face
    }

    private func group(_ name: String?, _ faces: [DetectedFace], id: UUID = UUID()) -> FaceGroup {
        FaceGroup(id: id, name: name, representativeFaceID: faces[0].id, faceIDs: faces.map(\.id))
    }

    @Test func marksOnlyTheFaceThatBarelyFits() {
        let close = [face(0), face(10), face(20), face(15)]
        let outlier = face(80)
        let all = close + [outlier]
        let doubts = FaceMatchDoubtEvaluator.evaluate(groups: [group(nil, all)], faces: all)
        #expect(doubts == [outlier.id: .weakResemblance])
    }

    @Test func namesTheOtherPersonAFaceResemblesMore() {
        let a = [face(0), face(5)], stray = face(50), b = [face(55), face(60)]
        let doubts = FaceMatchDoubtEvaluator.evaluate(
            groups: [group("Nora", a + [stray]), group("Kari", b)], faces: a + [stray] + b
        )
        #expect(doubts == [stray.id: .closerTo(name: "Kari")])

        // The same person split over two groups is not a contradiction.
        let split = FaceMatchDoubtEvaluator.evaluate(
            groups: [group("Nora", a + [stray]), group("nora ", b)], faces: a + [stray] + b
        )
        #expect(split.isEmpty)
    }

    @Test func confirmationHoldsOnlyInTheConfirmedGroup() {
        let id = UUID()
        let close = [face(0), face(10), face(5)]
        let vouched = face(80, confirmedIn: id)
        let all = close + [vouched]
        #expect(FaceMatchDoubtEvaluator.evaluate(groups: [group("Nora", all, id: id)], faces: all).isEmpty)
        #expect(FaceMatchDoubtEvaluator.evaluate(groups: [group("Nora", all)], faces: all)[vouched.id] != nil)
    }

    @Test func ignoresSingleFacesAndUnreadableEmbeddings() {
        let alone = face(0)
        let broken = DetectedFace(id: UUID(), imageURL: alone.imageURL, faceRect: .zero,
                                  featurePrintData: Data(), detectedAt: .now)
        #expect(FaceMatchDoubtEvaluator.evaluate(
            groups: [group("Nora", [alone]), group("Kari", [broken, face(0)])], faces: [alone, broken]
        ).isEmpty)
    }

    @Test func olderFaceDataDecodesWithoutConfirmation() throws {
        let original = face(0, confirmedIn: UUID())
        let data = try JSONEncoder().encode(original)
        #expect(try JSONDecoder().decode(DetectedFace.self, from: data).confirmedGroupID == original.confirmedGroupID)

        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["confirmedGroupID"] = nil
        let older = try JSONSerialization.data(withJSONObject: object)
        #expect(try JSONDecoder().decode(DetectedFace.self, from: older).confirmedGroupID == nil)
    }

    @Test func coarseOCRConfidenceMarksUncertainReadings() {
        func number(_ confidence: Float) -> NumberDetection {
            NumberDetection(imageURL: URL(fileURLWithPath: "/tmp/a.jpg"), number: 7,
                            numberConfidence: confidence, boundingBox: .zero)
        }
        #expect(number(0.5).isUncertainReading)
        #expect(!number(1).isUncertainReading)
    }
}
