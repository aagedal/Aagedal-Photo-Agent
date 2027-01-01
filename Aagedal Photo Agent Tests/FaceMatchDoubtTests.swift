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
        let kari = group("Kari", b)
        let doubts = FaceMatchDoubtEvaluator.evaluate(
            groups: [group("Nora", a + [stray]), kari], faces: a + [stray] + b
        )
        #expect(doubts == [stray.id: .closerTo(name: "Kari", groupID: kari.id)])

        // Not once the face was taken out of Kari's group, nor when Kari is already in that photo.
        var rejected = stray
        rejected.noteRejected(kari.id)
        #expect(FaceMatchDoubtEvaluator.evaluate(
            groups: [group("Nora", a + [rejected]), kari], faces: a + [rejected] + b
        )[stray.id] != .closerTo(name: "Kari", groupID: kari.id))
        let samePhoto = DetectedFace(id: UUID(), imageURL: stray.imageURL, faceRect: .zero,
                                     featurePrintData: b[0].featurePrintData, detectedAt: .now)
        let kariInPhoto = group("Kari", [samePhoto, b[1]])
        #expect(FaceMatchDoubtEvaluator.evaluate(
            groups: [group("Nora", a + [stray]), kariInPhoto], faces: a + [stray, samePhoto, b[1]]
        )[stray.id] != .closerTo(name: "Kari", groupID: kariInPhoto.id))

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

    @Test func unmatchedFaceOffersTheNamedPeopleItWouldFit() {
        let noraFaces = [face(0), face(5)], kariFaces = [face(20), face(25)], olaFaces = [face(170), face(175)]
        let nora = group("Nora", noraFaces), kari = group("Kari", kariFaces), ola = group("Ola", olaFaces)
        let named = noraFaces + kariFaces + olaFaces
        let loose = face(12)
        let single = group(nil, [loose])

        let doubts = FaceMatchDoubtEvaluator.evaluate(groups: [nora, kari, ola, single], faces: named + [loose])
        #expect(doubts[loose.id] == .couldBe([
            .init(name: "Nora", groupID: nora.id), .init(name: "Kari", groupID: kari.id)
        ]))

        // Rejected candidates are not offered again.
        var rejected = loose
        rejected.noteRejected(nora.id)
        rejected.noteRejected(kari.id)
        #expect(FaceMatchDoubtEvaluator.evaluate(
            groups: [nora, kari, ola, single], faces: named + [rejected]
        )[loose.id] == nil)

        // A face the user made its own group is left alone.
        var own = single
        own.userCreated = true
        #expect(FaceMatchDoubtEvaluator.evaluate(groups: [nora, kari, ola, own], faces: named + [loose])[loose.id] == nil)
    }

    @Test func rejectionsRoundTripAndOlderDataDecodes() throws {
        var original = face(0)
        let groupID = UUID()
        original.noteRejected(groupID)
        original.noteRejected(groupID)
        #expect(original.rejectedGroupIDs == [groupID])
        let decoded = try JSONDecoder().decode(DetectedFace.self, from: JSONEncoder().encode(original))
        #expect(decoded.hasRejected(groupID))
        original.clearRejection(of: groupID)
        #expect(original.rejectedGroupIDs == nil)

        let group = FaceGroup(id: UUID(), name: "Nora", representativeFaceID: UUID(), faceIDs: [])
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(group)) as? [String: Any])
        object["autoNamedFromKnownPeople"] = nil
        object["rejectedKnownPersonIDs"] = nil
        let older = try JSONDecoder().decode(FaceGroup.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(!older.isAutoNamedFromKnownPeople)
        #expect(older.rejectedKnownPersonIDs == nil)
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

/// Unit vector at `degrees` in a plane, so cosine distance = 1 - cos(angle between).
private func planar(_ degrees: Double) -> [Float] {
    let r = degrees * .pi / 180
    return [Float(cos(r)), Float(sin(r))]
}

@Suite struct KnownPeopleGroupMatcherTests {
    private let policy = KnownPeopleService.MatchPolicy(threshold: 0.68, minConfidence: 0.32, minConfidenceGap: 0.04)

    private func person(_ name: String, _ degrees: [Double]) -> KnownPeopleGroupMatcher.Person {
        .init(id: UUID(), name: name, vectors: degrees.map(planar))
    }

    @Test func oneStrayGalleryPhotoCannotCarryAMatch() {
        // Ola's gallery is around 0°, plus one wrong photo at 150° — another photo of the
        // stranger whose group sits at 90–94° (distance ≈ 0.5, a typical same-person distance).
        let ola = person("Ola", [0, 5, 10, 150])
        let stranger = KnownPeopleGroupMatcher.Group(id: UUID(), faceVectors: [planar(90), planar(92), planar(94)])
        let matches = KnownPeopleGroupMatcher.bestMatches(groups: [stranger], people: [ola], policy: policy)
        #expect(matches[stranger.id] == nil)
        // The single closest gallery photo alone would have said "Ola".
        #expect(KnownPeopleGroupMatcher.neighborDistance(from: planar(90), to: [planar(150)])! < policy.threshold)
    }

    @Test func mostFacesMustAgreeForAConfidentMatch() {
        let ola = person("Ola", [0, 5, 10])
        let mixed = KnownPeopleGroupMatcher.Group(
            id: UUID(), faceVectors: [planar(2), planar(4), planar(80), planar(85), planar(90)]
        )
        let consistent = KnownPeopleGroupMatcher.Group(id: UUID(), faceVectors: [planar(2), planar(8), planar(15)])
        let matches = KnownPeopleGroupMatcher.bestMatches(groups: [mixed, consistent], people: [ola], policy: policy)
        #expect(matches[consistent.id]?.isConfident == true)
        #expect(matches[mixed.id]?.isConfident != true)
    }

    @Test func rejectedPeopleAreNeverMatched() {
        let ola = person("Ola", [0, 5, 10])
        let group = KnownPeopleGroupMatcher.Group(id: UUID(), faceVectors: [planar(3)], rejectedPersonIDs: [ola.id])
        #expect(KnownPeopleGroupMatcher.bestMatches(groups: [group], people: [ola], policy: policy).isEmpty)
    }

    @Test func onlyTheBestGroupIsNamedAndNothingIsMerged() {
        let olaID = UUID()
        func match(_ group: UUID, _ distance: Float, confident: Bool = true) -> KnownPeopleGroupMatcher.Match {
            .init(groupID: group, personID: olaID, personName: "Ola", distance: distance,
                  sampledFaceCount: 3, agreeingFaceCount: 3, isConfident: confident)
        }
        let best = UUID(), second = UUID(), weak = UUID()
        let plan = KnownPeopleGroupMatcher.plan(
            matches: [best: match(best, 0.3), second: match(second, 0.4), weak: match(weak, 0.72, confident: false)],
            existingGroupByPerson: [:]
        )
        #expect(plan.autoNames.map(\.groupID) == [best])
        #expect(Set(plan.suggestions.map(\.groupID)) == [second, weak])
        #expect(plan.suggestions.allSatisfy { $0.targetGroupID == best })

        // A folder that already has Ola gets suggestions only, pointing at that group.
        let existing = UUID()
        let withExisting = KnownPeopleGroupMatcher.plan(
            matches: [best: match(best, 0.3)], existingGroupByPerson: [olaID: existing]
        )
        #expect(withExisting.autoNames.isEmpty)
        #expect(withExisting.suggestions.map(\.targetGroupID) == [existing])
    }

    @Test func nearlyAsCloseRunnerUpsAreKeptAsAlternatives() throws {
        let ola = person("Ola", [0, 2, 4])
        let kari = person("Kari", [6, 8, 10])  // nearly as close as Ola
        let per = person("Per", [40, 42, 44])  // suggestion-worthy on its own, but not close
        let group = KnownPeopleGroupMatcher.Group(id: UUID(), faceVectors: [planar(3), planar(4), planar(5)])
        let match = try #require(KnownPeopleGroupMatcher.bestMatches(
            groups: [group], people: [per, kari, ola], policy: policy
        )[group.id])
        #expect(match.personID == ola.id)
        #expect(match.alternatives.map(\.personID) == [kari.id])
    }

    @Test func runnerUpsPointAtTheGroupThatAlreadyHasThePerson() throws {
        let olaID = UUID(), kariID = UUID(), perID = UUID()
        let kariGroup = UUID(), unsure = UUID(), perGroup = UUID()
        let kariMatch = KnownPeopleGroupMatcher.Match(
            groupID: kariGroup, personID: kariID, personName: "Kari", distance: 0.3,
            sampledFaceCount: 3, agreeingFaceCount: 3, isConfident: true
        )
        let unsureMatch = KnownPeopleGroupMatcher.Match(
            groupID: unsure, personID: olaID, personName: "Ola", distance: 0.6,
            sampledFaceCount: 3, agreeingFaceCount: 1, isConfident: false,
            alternatives: [.init(personID: kariID, personName: "Kari", distance: 0.62),
                           .init(personID: perID, personName: "Per", distance: 0.63)]
        )
        let plan = KnownPeopleGroupMatcher.plan(
            matches: [kariGroup: kariMatch, unsure: unsureMatch], existingGroupByPerson: [perID: perGroup]
        )
        #expect(plan.autoNames.map(\.groupID) == [kariGroup])
        let suggestion = try #require(plan.suggestions.first)
        #expect(suggestion.groupID == unsure)
        #expect(suggestion.alternatives.map(\.personName) == ["Kari", "Per"])
        // Kari was named in the same pass, Per already had a group.
        #expect(suggestion.alternatives.map(\.targetGroupID) == [kariGroup, perGroup])
    }

    @Test func teamSheetPlayersAreAskedAboutFirst() throws {
        let martinID = UUID(), noraID = UUID(), siljeID = UUID()
        let unsure = UUID(), other = UUID(), confident = UUID()
        // Closest to Martin, but Nora (on the team sheet) is a close runner-up.
        let unsureMatch = KnownPeopleGroupMatcher.Match(
            groupID: unsure, personID: martinID, personName: "Martin", distance: 0.40,
            sampledFaceCount: 3, agreeingFaceCount: 3, isConfident: true,
            alternatives: [.init(personID: noraID, personName: "Nora", distance: 0.43, agreeingFaceCount: 2)]
        )
        let otherMatch = KnownPeopleGroupMatcher.Match(
            groupID: other, personID: martinID, personName: "Martin", distance: 0.30,
            sampledFaceCount: 3, agreeingFaceCount: 3, isConfident: false
        )
        let siljeMatch = KnownPeopleGroupMatcher.Match(
            groupID: confident, personID: siljeID, personName: "Silje", distance: 0.5,
            sampledFaceCount: 3, agreeingFaceCount: 2, isConfident: false
        )
        let onSheet: (UUID, String) -> Bool = { id, name in id == siljeID || name == "Nora" }
        let preferred = KnownPeopleGroupMatcher.preferring(
            [unsure: unsureMatch, other: otherMatch, confident: siljeMatch], isPrioritized: onSheet
        )
        let promoted = try #require(preferred[unsure])
        #expect(promoted.personID == noraID)
        #expect(promoted.agreeingFaceCount == 2)
        #expect(!promoted.isConfident)
        #expect(promoted.alternatives.map(\.personName) == ["Martin"])
        #expect(preferred[other] == otherMatch)

        let plan = KnownPeopleGroupMatcher.plan(matches: preferred, existingGroupByPerson: [:], isPrioritized: onSheet)
        #expect(plan.autoNames.isEmpty)
        // Team-sheet people first, though Martin's other group is the closest match.
        #expect(plan.suggestions.map(\.personName) == ["Nora", "Silje", "Martin"])
    }

    // MARK: Negative examples ("not this person")

    private func person(_ name: String, _ degrees: [Double], not negatives: [Double]) -> KnownPeopleGroupMatcher.Person {
        .init(id: UUID(), name: name, vectors: degrees.map(planar), negativeVectors: negatives.map(planar))
    }

    @Test func aLookAlikeTheUserRejectedIsNotOfferedAgain() {
        // A teammate around 50° is close enough to Thale (around 0–10°) for a confident match.
        let teammate = KnownPeopleGroupMatcher.Group(id: UUID(), faceVectors: [planar(50), planar(52), planar(54)])
        let thale = person("Thale", [0, 5, 10])
        #expect(KnownPeopleGroupMatcher.bestMatches(groups: [teammate], people: [thale], policy: policy)[teammate.id]?.isConfident == true)

        // After "Not Thale" on one of the teammate's faces, the teammate is not offered as Thale.
        let corrected = person("Thale", [0, 5, 10], not: [52])
        #expect(KnownPeopleGroupMatcher.bestMatches(groups: [teammate], people: [corrected], policy: policy).isEmpty)
    }

    @Test func aFewRejectedLookingFacesOnlyDowngradeToASuggestion() throws {
        let thale = person("Thale", [0, 5, 10], not: [52])
        let group = KnownPeopleGroupMatcher.Group(id: UUID(), faceVectors: [planar(2), planar(4), planar(52)])
        let match = try #require(KnownPeopleGroupMatcher.bestMatches(groups: [group], people: [thale], policy: policy)[group.id])
        #expect(match.vetoedFaceCount == 1)
        #expect(!match.isConfident)
    }

    @Test func negativesFarFromThePersonDoNotHurtRealMatches() throws {
        let thale = person("Thale", [0, 5, 10], not: [52, 60])
        let group = KnownPeopleGroupMatcher.Group(id: UUID(), faceVectors: [planar(2), planar(4), planar(6)])
        let match = try #require(KnownPeopleGroupMatcher.bestMatches(groups: [group], people: [thale], policy: policy)[group.id])
        #expect(match.vetoedFaceCount == 0)
        #expect(match.isConfident)
    }

    @Test func mergedNegativesDropDuplicatesGallerySamplesAndTheOldest() {
        let base = Date(timeIntervalSince1970: 1_000)
        func example(_ byte: UInt8, _ seconds: Double, id: UUID = UUID()) -> KnownPersonNegativeExample {
            .init(id: id, featurePrintData: Data([byte]), addedAt: base.addingTimeInterval(seconds))
        }
        let shared = example(1, 0)
        let duplicateBytes = example(1, 5)
        let inGallery = example(2, 10)
        let old = example(3, 1)
        let new = example(4, 20)
        let merged = KnownPersonNegativeExample.merged(
            [[shared, inGallery, old], [shared, duplicateBytes, new]],
            excludingGalleryData: [Data([2])], limit: 2
        )
        #expect(merged.map(\.id) == [new.id, old.id])
        let unlimited = KnownPersonNegativeExample.merged([[shared, inGallery, old], [shared, duplicateBytes, new]],
                                                          excludingGalleryData: [Data([2])])
        #expect(Set(unlimited.map(\.id)) == [shared.id, old.id, new.id])
    }

    @Test func recordsWithoutNegativesStayReadableAndKeyless() throws {
        let person = KnownPerson(name: "Thale")
        let data = try JSONEncoder().encode(person)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["negativeExamples"] == nil)
        #expect(try JSONDecoder().decode(KnownPerson.self, from: data).negativeExamples == nil)
    }
}

@Suite struct FaceClusteringRulesTests {
    private func face(_ degrees: Double, photo: String, groupID: UUID? = nil, quality: Float = 0.9) -> DetectedFace {
        DetectedFace(id: UUID(), imageURL: URL(fileURLWithPath: "/tmp/rules/\(photo).jpg"), faceRect: .zero,
                     featurePrintData: EmbeddingCodec.encode(planar(degrees)), groupID: groupID,
                     detectedAt: .now, qualityScore: quality)
    }

    @Test func twoFacesFromOnePhotoNeverShareAGroup() {
        // A mirror: the same person twice in one photo, plus that person in another photo.
        let a = face(0, photo: "mirror"), b = face(2, photo: "mirror"), c = face(1, photo: "other")
        let groups = FaceDetectionService().clusterFacesWithAlgorithm(
            [a, b, c], allFaces: [a, b, c], existingGroups: [], config: FaceDetectionService.DetectionConfig()
        )
        for group in groups {
            let photos = group.faceIDs.compactMap { id in [a, b, c].first { $0.id == id }?.photoKey }
            #expect(Set(photos).count == photos.count)
        }
        #expect(groups.count == 2)
    }

    @Test func newFaceSkipsAGroupAlreadyInItsPhoto() {
        let groupID = UUID()
        let member = face(0, photo: "p1", groupID: groupID)
        let existing = FaceGroup(id: groupID, name: nil, representativeFaceID: member.id, faceIDs: [member.id])
        let samePhoto = face(1, photo: "p1"), otherPhoto = face(1, photo: "p2")
        let groups = FaceDetectionService().clusterFacesWithAlgorithm(
            [samePhoto, otherPhoto], allFaces: [member, samePhoto, otherPhoto],
            existingGroups: [existing], config: FaceDetectionService.DetectionConfig()
        )
        let joined = groups.first { $0.id == groupID }?.faceIDs ?? []
        #expect(joined.contains(otherPhoto.id))
        #expect(!joined.contains(samePhoto.id))
    }

    @Test func nearTieBetweenTwoNamedPeopleIsLeftOut() {
        let noraID = UUID(), kariID = UUID()
        let nora = face(0, photo: "n", groupID: noraID), kari = face(40, photo: "k", groupID: kariID)
        let groups = [
            FaceGroup(id: noraID, name: "Nora", representativeFaceID: nora.id, faceIDs: [nora.id]),
            FaceGroup(id: kariID, name: "Kari", representativeFaceID: kari.id, faceIDs: [kari.id]),
        ]
        let between = face(20, photo: "x")
        let result = FaceDetectionService().clusterFacesWithAlgorithm(
            [between], allFaces: [nora, kari, between], existingGroups: groups,
            config: FaceDetectionService.DetectionConfig()
        )
        #expect(!result.contains { $0.id == noraID && $0.faceIDs.contains(between.id) })
        #expect(!result.contains { $0.id == kariID && $0.faceIDs.contains(between.id) })

        // Two unnamed groups that close are probably one person split in two: no hold-back.
        let unnamed = groups.map { var g = $0; g.name = nil; return g }
        let joined = FaceDetectionService().clusterFacesWithAlgorithm(
            [between], allFaces: [nora, kari, between], existingGroups: unnamed,
            config: FaceDetectionService.DetectionConfig()
        )
        #expect(joined.contains { [noraID, kariID].contains($0.id) && $0.faceIDs.contains(between.id) })
    }

    @Test func rejectedPairsAreNotSuggestedAsMerges() {
        let aID = UUID(), bID = UUID()
        var a1 = face(0, photo: "a1", groupID: aID)
        let b1 = face(50, photo: "b1", groupID: bID)
        let a = FaceGroup(id: aID, name: nil, representativeFaceID: a1.id, faceIDs: [a1.id])
        let b = FaceGroup(id: bID, name: nil, representativeFaceID: b1.id, faceIDs: [b1.id])
        let service = FaceDetectionService()
        // cos(50°) ≈ 0.64 → distance ≈ 0.36: inside a 0.33…0.38 suggestion window.
        #expect(service.computeMergeSuggestions(groups: [a, b], faces: [a1, b1], threshold: 0.33).count == 1)

        var marked = a
        marked.notSamePersonAsGroupIDs = [bID]
        #expect(service.computeMergeSuggestions(groups: [marked, b], faces: [a1, b1], threshold: 0.33).isEmpty)

        a1.noteRejected(bID)
        #expect(service.computeMergeSuggestions(groups: [a, b], faces: [a1, b1], threshold: 0.33).isEmpty)
    }

    @Test func autoNamedGroupsDoNotEarnTheLooserRefineThreshold() {
        let namedID = UUID(), looseID = UUID()
        let named = face(0, photo: "n", groupID: namedID), loose = face(48, photo: "l", groupID: looseID)
        var namedGroup = FaceGroup(id: namedID, name: "Ola", representativeFaceID: named.id, faceIDs: [named.id])
        let looseGroup = FaceGroup(id: looseID, name: nil, representativeFaceID: loose.id, faceIDs: [loose.id])
        let service = FaceDetectionService()
        // distance ≈ 0.33: outside 0.30, inside 0.30 × 1.15.
        #expect(service.computeRefinementSuggestions(groups: [namedGroup, looseGroup], faces: [named, loose], threshold: 0.30).count == 1)
        namedGroup.autoNamedFromKnownPeople = true
        #expect(service.computeRefinementSuggestions(groups: [namedGroup, looseGroup], faces: [named, loose], threshold: 0.30).isEmpty)
    }
}

@Suite struct KnownPeopleGalleryCuratorTests {
    private func candidate(_ degrees: Double, quality: Float = 0.8, confirmed: Bool = false,
                           doubtful: Bool = false) -> KnownPeopleGalleryCurator.Candidate {
        .init(id: UUID(), vector: planar(degrees), quality: quality, isConfirmed: confirmed, isDoubtful: doubtful)
    }

    @Test func leavesOutDoubtfulFacesAndOutliersUnlessVouchedFor() {
        let good = [0.0, 2, 4, 6, 8, 10].map { candidate($0) }
        let doubtful = candidate(3, doubtful: true)
        let outlier = candidate(120)
        let vouched = candidate(125, confirmed: true)
        let chosen = Set(KnownPeopleGalleryCurator.selectForEnrollment(
            good + [doubtful, outlier, vouched], existing: [], outlierDistance: 0.60
        ))
        #expect(chosen.isSuperset(of: Set(good.map(\.id))))
        #expect(!chosen.contains(doubtful.id))
        #expect(!chosen.contains(outlier.id))
        #expect(chosen.contains(vouched.id))
    }

    @Test func capsNewPhotosAndPrefersVariety() {
        let nearDuplicates = (0..<20).map { candidate(Double($0) * 0.1) }
        let distinct = candidate(30)
        let chosen = KnownPeopleGalleryCurator.selectForEnrollment(
            nearDuplicates + [distinct], existing: [planar(0)], maxNew: 3
        )
        #expect(chosen.count == 3)
        #expect(chosen.first == distinct.id)
    }

    @Test func neverReturnsNothingForAGroupWithFaces() {
        let only = candidate(0, doubtful: true)
        #expect(KnownPeopleGalleryCurator.selectForEnrollment([only], existing: []) == [only.id])
    }

    @Test func flagsGalleryPhotosUnlikeTheRest() {
        func example(_ degrees: Double) -> PersonEmbedding {
            PersonEmbedding(featurePrintData: EmbeddingCodec.encode(planar(degrees)), sourceDescription: nil)
        }
        let stray = example(140)
        let person = KnownPerson(name: "Ola", embeddings: [example(0), example(5), example(10), example(3), stray])
        #expect(KnownPeopleGalleryCurator.outlierEmbeddingIDs(of: person) == [stray.id])
    }
}

@MainActor
@Suite struct FaceReviewQueueTests {
    private let folder = URL(fileURLWithPath: "/synthetic-face-review")

    private func face(_ degrees: Double, photo: String, groupID: UUID, quality: Float = 0.9) -> DetectedFace {
        DetectedFace(id: UUID(), imageURL: folder.appendingPathComponent("\(photo).jpg"), faceRect: .zero,
                     featurePrintData: EmbeddingCodec.encode(planar(degrees)), groupID: groupID,
                     detectedAt: .now, qualityScore: quality, captureQuality: quality)
    }

    private func model(groups: [FaceGroup], faces: [DetectedFace]) -> FaceRecognitionViewModel {
        let model = FaceRecognitionViewModel(readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine())
        model.faceData = FolderFaceData(folderURL: folder, faces: faces, groups: groups,
                                        lastScanDate: Date(), scanComplete: true)
        return model
    }

    @Test func automaticNamesAreReviewedAndARejectedPersonStaysRejected() throws {
        let groupID = UUID(), personID = UUID()
        let f = face(0, photo: "a", groupID: groupID)
        var group = FaceGroup(id: groupID, name: "Ola", representativeFaceID: f.id, faceIDs: [f.id])
        group.knownPersonID = personID
        group.autoNamedFromKnownPeople = true
        let model = model(groups: [group], faces: [f])

        let item = try #require(model.faceReviewItems.first)
        #expect(item.kind == .autoNamed(groupID: groupID, name: "Ola"))

        model.rejectFaceReviewItem(item)
        let after = try #require(model.group(byID: groupID))
        #expect(after.name == nil)
        #expect(after.rejectedKnownPersonIDs == [personID])
        #expect(model.faceReviewItems.isEmpty)

        model.undoLastFaceReviewStep()
        #expect(model.group(byID: groupID)?.name == "Ola")
        #expect(model.group(byID: groupID)?.isAutoNamedFromKnownPeople == true)

        model.acceptFaceReviewItem(item)
        #expect(model.group(byID: groupID)?.isAutoNamedFromKnownPeople == false)
        #expect(model.faceReviewItems.isEmpty)
    }

    @Test func takingAFaceOutRemembersTheGroup() throws {
        let groupID = UUID()
        let a = face(0, photo: "a", groupID: groupID), b = face(5, photo: "b", groupID: groupID)
        let group = FaceGroup(id: groupID, name: nil, representativeFaceID: a.id, faceIDs: [a.id, b.id])
        let model = model(groups: [group], faces: [a, b])
        model.moveToUnmatched([b.id])
        let moved = try #require(model.faceData?.faces.first { $0.id == b.id })
        #expect(moved.hasRejected(groupID))
        #expect(moved.groupID != groupID)
    }

    @Test func rejectedMergeIsRememberedOnBothGroups() throws {
        let aID = UUID(), bID = UUID()
        let a = face(0, photo: "a", groupID: aID), b = face(5, photo: "b", groupID: bID)
        let groups = [
            FaceGroup(id: aID, name: "Nora", representativeFaceID: a.id, faceIDs: [a.id]),
            FaceGroup(id: bID, name: nil, representativeFaceID: b.id, faceIDs: [b.id], userCreated: true),
        ]
        let model = model(groups: groups, faces: [a, b])
        model.mergeSuggestions = [MergeSuggestion(group1ID: aID, group2ID: bID, similarity: 0.5)]
        let item = try #require(model.faceReviewItems.first {
            if case .possibleMerge = $0.kind { true } else { false }
        })
        // The named group is the one the other would merge into.
        #expect(item.kind == .possibleMerge(groupID: bID, otherGroupID: aID, similarity: 0.5))
        model.rejectFaceReviewItem(item)
        #expect(model.group(byID: aID)?.notSamePersonAsGroupIDs == [bID])
        #expect(model.group(byID: bID)?.notSamePersonAsGroupIDs == [aID])
        #expect(model.mergeSuggestions.isEmpty)
    }

    @Test func acceptingAKnownPersonSuggestionMergesIntoTheGroupThatHasThePerson() throws {
        let olaGroupID = UUID(), otherID = UUID(), personID = UUID()
        let a = face(0, photo: "a", groupID: olaGroupID), b = face(5, photo: "b", groupID: otherID)
        var ola = FaceGroup(id: olaGroupID, name: "Ola", representativeFaceID: a.id, faceIDs: [a.id])
        ola.knownPersonID = personID
        let other = FaceGroup(id: otherID, name: nil, representativeFaceID: b.id, faceIDs: [b.id], userCreated: true)
        let model = model(groups: [ola, other], faces: [a, b])
        model.knownPersonSuggestions = [KnownPersonSuggestion(
            groupID: otherID, personID: personID, personName: "Ola", confidence: 0.6,
            sampledFaceCount: 1, matchedFaceCount: 1, targetGroupID: olaGroupID
        )]
        let item = try #require(model.faceReviewItems.first)
        model.acceptFaceReviewItem(item)
        #expect(model.group(byID: otherID) == nil)
        #expect(Set(model.group(byID: olaGroupID)?.faceIDs ?? []) == [a.id, b.id])
        #expect(model.knownPersonSuggestions.isEmpty)
    }

    @Test func aRunnerUpNamesTheGroupInstead() throws {
        let groupID = UUID(), olaID = UUID(), kariID = UUID()
        let f = face(0, photo: "a", groupID: groupID)
        let group = FaceGroup(id: groupID, name: nil, representativeFaceID: f.id, faceIDs: [f.id], userCreated: true)
        let model = model(groups: [group], faces: [f])
        model.knownPersonSuggestions = [KnownPersonSuggestion(
            groupID: groupID, personID: olaID, personName: "Ola", confidence: 0.4,
            sampledFaceCount: 1, matchedFaceCount: 1,
            alternatives: [.init(personID: kariID, personName: "Kari", confidence: 0.38)]
        )]
        let item = try #require(model.faceReviewItems.first)
        let alternative = try #require(item.alternatives.first)
        #expect(alternative.name == "Kari")

        model.chooseFaceReviewAlternative(alternative, for: item)
        #expect(model.group(byID: groupID)?.name == "Kari")
        #expect(model.group(byID: groupID)?.knownPersonID == kariID)
        #expect(model.faceReviewItems.isEmpty)

        model.undoLastFaceReviewStep()
        #expect(model.group(byID: groupID)?.name == nil)
        #expect(model.faceReviewItems.first?.alternatives.map(\.name) == ["Kari"])
    }

    @Test func aFaceThatIsSomeoneElseGetsAGroupOfItsOwn() throws {
        let noraID = UUID(), kariID = UUID()
        let a = face(0, photo: "a", groupID: noraID), b = face(5, photo: "b", groupID: noraID)
        let stray = face(50, photo: "c", groupID: noraID)
        let k = face(55, photo: "d", groupID: kariID)
        let groups = [
            FaceGroup(id: noraID, name: "Nora", representativeFaceID: a.id, faceIDs: [a.id, b.id, stray.id]),
            FaceGroup(id: kariID, name: "Kari", representativeFaceID: k.id, faceIDs: [k.id]),
        ]
        let model = model(groups: groups, faces: [a, b, stray, k])
        let item = FaceRecognitionViewModel.FaceReviewItem(kind: .uncertainFace(
            faceID: stray.id, groupID: noraID, doubt: .closerTo(name: "Kari", groupID: kariID)
        ))

        model.newPersonForFaceReviewItem(item)
        let moved = try #require(model.face(byID: stray.id))
        let newGroup = try #require(moved.groupID.flatMap { model.group(byID: $0) })
        #expect(newGroup.id != noraID && newGroup.id != kariID)
        #expect(newGroup.faceIDs == [stray.id])
        #expect(newGroup.name == nil)
        #expect(newGroup.userCreated == true)
        // Neither Nora nor Kari is offered for it again.
        #expect(moved.hasRejected(noraID))
        #expect(moved.hasRejected(kariID))

        model.undoLastFaceReviewStep()
        #expect(model.face(byID: stray.id)?.groupID == noraID)
    }

    @Test func draggingACardsFaceOntoAGroupPutsItThereInOneUndoableStep() throws {
        let noraID = UUID(), kariID = UUID()
        let a = face(0, photo: "a", groupID: noraID), b = face(5, photo: "b", groupID: noraID)
        let stray = face(50, photo: "c", groupID: noraID)
        let k = face(55, photo: "d", groupID: kariID)
        let groups = [
            FaceGroup(id: noraID, name: "Nora", representativeFaceID: a.id, faceIDs: [a.id, b.id, stray.id]),
            FaceGroup(id: kariID, name: "Kari", representativeFaceID: k.id, faceIDs: [k.id]),
        ]
        let model = model(groups: groups, faces: [a, b, stray, k])
        let item = FaceRecognitionViewModel.FaceReviewItem(kind: .uncertainFace(
            faceID: stray.id, groupID: noraID, doubt: .weakResemblance
        ))

        #expect(model.dropFaceReviewItem(item, onGroup: kariID))
        #expect(model.face(byID: stray.id)?.groupID == kariID)
        #expect(model.lastFaceReviewStep?.summary == "Moved face to Kari")

        model.undoLastFaceReviewStep()
        #expect(model.face(byID: stray.id)?.groupID == noraID)

        // Onto its own group it stays, as Yes.
        #expect(model.dropFaceReviewItem(item, onGroup: noraID))
        #expect(model.face(byID: stray.id)?.groupID == noraID)
        #expect(model.lastFaceReviewStep?.summary == "Kept face in its group")

        // Onto empty space it is someone else.
        model.undoLastFaceReviewStep()
        #expect(model.dropFaceReviewItemOnEmptySpace(item))
        let newGroupID = try #require(model.face(byID: stray.id)?.groupID)
        #expect(newGroupID != noraID && newGroupID != kariID)
    }

    @Test func draggingACardsGroupOntoAnotherGroupMergesIt() throws {
        let olaGroupID = UUID(), otherID = UUID(), kariID = UUID(), personID = UUID()
        let a = face(0, photo: "a", groupID: olaGroupID), b = face(5, photo: "b", groupID: otherID)
        let k = face(60, photo: "c", groupID: kariID)
        var ola = FaceGroup(id: olaGroupID, name: "Ola", representativeFaceID: a.id, faceIDs: [a.id])
        ola.knownPersonID = personID
        let other = FaceGroup(id: otherID, name: nil, representativeFaceID: b.id, faceIDs: [b.id], userCreated: true)
        let kari = FaceGroup(id: kariID, name: "Kari", representativeFaceID: k.id, faceIDs: [k.id])
        let model = model(groups: [ola, other, kari], faces: [a, b, k])
        model.knownPersonSuggestions = [KnownPersonSuggestion(
            groupID: otherID, personID: personID, personName: "Ola", confidence: 0.6,
            sampledFaceCount: 1, matchedFaceCount: 1, targetGroupID: olaGroupID
        )]
        // The card suggests Ola; the photographer sees it is Kari and drags it there.
        let item = try #require(model.faceReviewItems.first)
        let payload = FaceRecognitionViewModel.faceReviewDragPayload(for: item)
        let id = try #require(FaceRecognitionViewModel.faceReviewItemID(fromDragPayload: payload))
        #expect(!model.faceReviewDragIsFace(payload))

        // A whole group can't go to Unmatched, onto itself, or onto empty space.
        #expect(!model.dropFaceReviewItem(id: id, onGroup: FaceRecognitionViewModel.unmatchedGroupID))
        #expect(!model.dropFaceReviewItem(id: id, onGroup: otherID))
        #expect(!model.dropFaceReviewItemOnEmptySpace(id: id))
        #expect(model.group(byID: otherID) != nil)

        #expect(model.dropFaceReviewItem(id: id, onGroup: kariID))
        #expect(model.group(byID: otherID) == nil)
        #expect(Set(model.group(byID: kariID)?.faceIDs ?? []) == [k.id, b.id])
        #expect(model.knownPersonSuggestions.isEmpty)
        #expect(model.lastFaceReviewStep?.summary == "Merged into Kari")

        model.undoLastFaceReviewStep()
        #expect(model.group(byID: otherID)?.faceIDs == [b.id])
        #expect(model.knownPersonSuggestions.map(\.groupID) == [otherID])
    }

    @Test func aDragPayloadThatIsNoCardIsIgnored() {
        #expect(FaceRecognitionViewModel.faceReviewItemID(fromDragPayload: "number:\(UUID().uuidString)") == nil)
        #expect(FaceRecognitionViewModel.faceReviewItemID(fromDragPayload: "review:") == nil)
        let model = model(groups: [], faces: [])
        #expect(!model.dropFaceReviewItem(id: "face:\(UUID().uuidString)", onGroup: UUID()))
    }

    @Test func groupsWhoseFacesAreAllTooBlurryAreNotAsked() throws {
        let sharpID = UUID(), blurryID = UUID(), personID = UUID()
        let sharpBest = face(0, photo: "a", groupID: sharpID, quality: 0.6)
        let sharpOther = face(2, photo: "b", groupID: sharpID, quality: 0.3)
        let blurry = face(5, photo: "c", groupID: blurryID, quality: 0.01)
        let groups = [
            FaceGroup(id: sharpID, name: nil, representativeFaceID: sharpOther.id,
                      faceIDs: [sharpOther.id, sharpBest.id], userCreated: true),
            FaceGroup(id: blurryID, name: nil, representativeFaceID: blurry.id, faceIDs: [blurry.id], userCreated: true),
        ]
        let model = model(groups: groups, faces: [sharpBest, sharpOther, blurry])
        model.displayQualityThreshold = 0.15
        func suggestion(_ groupID: UUID) -> KnownPersonSuggestion {
            KnownPersonSuggestion(groupID: groupID, personID: personID, personName: "Ola", confidence: 0.4,
                                  sampledFaceCount: 1, matchedFaceCount: 1)
        }
        model.knownPersonSuggestions = [suggestion(sharpID), suggestion(blurryID)]

        let items = model.faceReviewItems
        #expect(items.map(\.groupID) == [sharpID])
        // The crop and the photo show the group's best face, not the stored representative.
        #expect(items.first?.focusFaceID(in: model) == sharpBest.id)
    }

    @Test func theBrowsersFiltersLimitTheQueueToTheirPhotos() throws {
        let aID = UUID(), bID = UUID(), personID = UUID()
        let sharp = face(0, photo: "a1", groupID: aID, quality: 0.8)
        let select = face(1, photo: "a2", groupID: aID, quality: 0.4)
        let other = face(40, photo: "b1", groupID: bID)
        let groups = [
            FaceGroup(id: aID, name: nil, representativeFaceID: sharp.id, faceIDs: [sharp.id, select.id], userCreated: true),
            FaceGroup(id: bID, name: nil, representativeFaceID: other.id, faceIDs: [other.id], userCreated: true),
        ]
        let model = model(groups: groups, faces: [sharp, select, other])
        model.displayQualityThreshold = 0.15
        model.knownPersonSuggestions = [aID, bID].map {
            KnownPersonSuggestion(groupID: $0, personID: personID, personName: "Ola", confidence: 0.4,
                                  sampledFaceCount: 1, matchedFaceCount: 1)
        }
        #expect(model.faceReviewItems.count == 2)

        // Only a2 passes the browser's filters, such as a star rating given to the selects.
        model.setReviewPhotoScope([folder.appendingPathComponent("a2.jpg")])
        let items = model.faceReviewItems
        #expect(items.map(\.groupID) == [aID])
        #expect(model.allFaceReviewItems.count == 2)
        // The queue shows the face in the selected photo, though another face is sharper.
        #expect(items.first?.focusFaceID(in: model) == select.id)

        model.setReviewPhotoScope(nil)
        #expect(model.faceReviewItems.count == 2)
        #expect(model.faceReviewItems.first { $0.groupID == aID }?.focusFaceID(in: model) == sharp.id)
    }

    @Test func namingAFaceInAnUnnamedGroupKeepsItThereAndNamesTheGroup() throws {
        let groupID = UUID()
        let a = face(0, photo: "a", groupID: groupID), b = face(5, photo: "b", groupID: groupID)
        let loose = face(30, photo: "c", groupID: groupID)
        let group = FaceGroup(id: groupID, name: nil, representativeFaceID: a.id, faceIDs: [a.id, b.id, loose.id])
        let model = model(groups: [group], faces: [a, b, loose])
        let item = FaceRecognitionViewModel.FaceReviewItem(kind: .uncertainFace(
            faceID: loose.id, groupID: groupID, doubt: .weakResemblance
        ))
        #expect(model.faceReviewNaming(for: item) == .nameGroup)

        model.nameFaceReviewItem(item, name: "  Nora ")
        #expect(model.group(byID: groupID)?.name == "Nora")
        #expect(model.face(byID: loose.id)?.confirmedGroupID == groupID)
        #expect(model.lastFaceReviewStep?.summary == "Named Nora")

        // One step: the name and the confirmation go together.
        model.undoLastFaceReviewStep()
        #expect(model.group(byID: groupID)?.name == nil)
        #expect(model.face(byID: loose.id)?.confirmedGroupID == nil)
    }

    @Test func aNameAnotherGroupHasMovesTheFaceThereAndANewNameGetsAGroup() throws {
        let noraID = UUID(), loneID = UUID(), otherLoneID = UUID()
        let n = face(0, photo: "a", groupID: noraID)
        let lone = face(5, photo: "b", groupID: loneID), otherLone = face(60, photo: "c", groupID: otherLoneID)
        let groups = [
            FaceGroup(id: noraID, name: "Nora", representativeFaceID: n.id, faceIDs: [n.id]),
            FaceGroup(id: loneID, name: nil, representativeFaceID: lone.id, faceIDs: [lone.id]),
            FaceGroup(id: otherLoneID, name: nil, representativeFaceID: otherLone.id, faceIDs: [otherLone.id]),
        ]
        let model = model(groups: groups, faces: [n, lone, otherLone])
        func unmatched(_ face: DetectedFace, _ groupID: UUID) -> FaceRecognitionViewModel.FaceReviewItem {
            .init(kind: .uncertainFace(faceID: face.id, groupID: groupID,
                                       doubt: .couldBe([.init(name: "Nora", groupID: noraID)])))
        }
        #expect(model.faceReviewNaming(for: unmatched(lone, loneID)) == .nameFace)

        // Typed in another case, the name still means the group that has it.
        model.nameFaceReviewItem(unmatched(lone, loneID), name: "nora")
        #expect(model.face(byID: lone.id)?.groupID == noraID)
        #expect(model.group(byID: noraID)?.name == "Nora")

        model.nameFaceReviewItem(unmatched(otherLone, otherLoneID), name: "Kari")
        let kari = try #require(model.face(byID: otherLone.id)?.groupID.flatMap { model.group(byID: $0) })
        #expect(kari.name == "Kari")
        #expect(kari.faceIDs == [otherLone.id])
        #expect(kari.userCreated == true)
        // Nora isn't offered for it again.
        #expect(model.face(byID: otherLone.id)?.hasRejected(noraID) == true)
    }

    @Test func anotherNameForASuggestedPersonRejectsTheSuggestion() throws {
        let groupID = UUID(), olaID = UUID()
        let f = face(0, photo: "a", groupID: groupID)
        let group = FaceGroup(id: groupID, name: nil, representativeFaceID: f.id, faceIDs: [f.id], userCreated: true)
        let model = model(groups: [group], faces: [f])
        model.knownPersonSuggestions = [KnownPersonSuggestion(
            groupID: groupID, personID: olaID, personName: "Ola", confidence: 0.4,
            sampledFaceCount: 1, matchedFaceCount: 1
        )]
        let item = try #require(model.faceReviewItems.first)
        #expect(model.faceReviewNaming(for: item) == .otherName)

        model.nameFaceReviewItem(item, name: "Per")
        let named = try #require(model.group(byID: groupID))
        #expect(named.name == "Per")
        #expect(named.knownPersonID == nil)
        #expect(named.rejectedKnownPersonIDs == [olaID])
        #expect(model.faceReviewItems.isEmpty)

        // Typing the suggested name is the same as Yes.
        model.undoLastFaceReviewStep()
        model.nameFaceReviewItem(try #require(model.faceReviewItems.first), name: "ola")
        #expect(model.group(byID: groupID)?.name == "Ola")
        #expect(model.group(byID: groupID)?.knownPersonID == olaID)
    }

    @Test func theGridMarksTheGroupTheAnswerPointsTo() {
        typealias Item = FaceRecognitionViewModel.FaceReviewItem
        let faceID = UUID(), ownID = UUID(), noraID = UUID(), kariID = UUID(), personID = UUID()
        // A face that may not belong stays in its own group with a Yes.
        #expect(Item(kind: .uncertainFace(faceID: faceID, groupID: ownID, doubt: .weakResemblance)).targetGroupID == ownID)
        #expect(Item(kind: .uncertainFace(faceID: faceID, groupID: ownID,
                                          doubt: .closerTo(name: "Kari", groupID: kariID))).targetGroupID == ownID)
        // An unmatched face goes to its best candidate.
        #expect(Item(kind: .uncertainFace(faceID: faceID, groupID: ownID, doubt: .couldBe([
            .init(name: "Nora", groupID: noraID), .init(name: "Kari", groupID: kariID),
        ]))).targetGroupID == noraID)
        // A group merges into the group that has the person, or is named itself.
        let suggestion = KnownPersonSuggestion(groupID: ownID, personID: personID, personName: "Nora", confidence: 0.6,
                                               sampledFaceCount: 1, matchedFaceCount: 1, targetGroupID: noraID)
        #expect(Item(kind: .knownPerson(suggestion)).targetGroupID == noraID)
        #expect(Item(kind: .autoNamed(groupID: ownID, name: "Nora")).targetGroupID == ownID)
        #expect(Item(kind: .possibleMerge(groupID: ownID, otherGroupID: noraID, similarity: 0.5)).targetGroupID == noraID)
    }

    @Test func twoUnnamedGroupsCanBeMergedAndNamedAtOnce() throws {
        let aID = UUID(), bID = UUID(), namedID = UUID()
        let a = face(0, photo: "a", groupID: aID), b = face(5, photo: "b", groupID: bID)
        let n = face(40, photo: "c", groupID: namedID)
        let groups = [
            FaceGroup(id: aID, name: nil, representativeFaceID: a.id, faceIDs: [a.id], userCreated: true),
            FaceGroup(id: bID, name: nil, representativeFaceID: b.id, faceIDs: [b.id], userCreated: true),
            FaceGroup(id: namedID, name: "Nora", representativeFaceID: n.id, faceIDs: [n.id]),
        ]
        let model = model(groups: groups, faces: [a, b, n])
        let unnamedPair = FaceRecognitionViewModel.FaceReviewItem(kind: .possibleMerge(groupID: aID, otherGroupID: bID, similarity: 0.5))
        let withNamed = FaceRecognitionViewModel.FaceReviewItem(kind: .possibleMerge(groupID: aID, otherGroupID: namedID, similarity: 0.5))
        #expect(model.faceReviewNaming(for: unnamedPair) == .mergeAndName)
        #expect(model.faceReviewNaming(for: withNamed) == .otherName)

        model.nameFaceReviewItem(unnamedPair, name: "Kari")
        #expect(model.group(byID: aID) == nil)
        #expect(model.group(byID: bID)?.name == "Kari")
        #expect(Set(model.group(byID: bID)?.faceIDs ?? []) == [a.id, b.id])
    }

    @Test func namingAnUnnamedGroupAfterAnotherGroupMergesTheWholeGroup() throws {
        let groupID = UUID(), kariID = UUID()
        let a = face(0, photo: "a", groupID: groupID), b = face(5, photo: "b", groupID: groupID)
        let loose = face(30, photo: "c", groupID: groupID), k = face(60, photo: "d", groupID: kariID)
        let groups = [
            FaceGroup(id: groupID, name: nil, representativeFaceID: a.id, faceIDs: [a.id, b.id, loose.id]),
            FaceGroup(id: kariID, name: "Kari", representativeFaceID: k.id, faceIDs: [k.id]),
        ]
        let model = model(groups: groups, faces: [a, b, loose, k])
        let item = FaceRecognitionViewModel.FaceReviewItem(kind: .uncertainFace(
            faceID: loose.id, groupID: groupID, doubt: .weakResemblance
        ))
        #expect(model.faceReviewNaming(for: item) == .nameGroup)

        model.nameFaceReviewItem(item, name: "kari")
        #expect(model.group(byID: groupID) == nil)
        #expect(Set(model.group(byID: kariID)?.faceIDs ?? []) == [a.id, b.id, loose.id, k.id])
    }

    @Test func yesToASuggestionNamesTheGroupWhenItsTargetLostThePerson() throws {
        let groupID = UUID(), targetID = UUID(), olaID = UUID()
        let f = face(0, photo: "a", groupID: groupID), t = face(5, photo: "b", groupID: targetID)
        let groups = [
            FaceGroup(id: groupID, name: nil, representativeFaceID: f.id, faceIDs: [f.id], userCreated: true),
            FaceGroup(id: targetID, name: nil, representativeFaceID: t.id, faceIDs: [t.id], userCreated: true),
        ]
        let model = model(groups: groups, faces: [f, t])
        // The suggestion still points at a group that was Ola, but the user took the name off it.
        let suggestion = KnownPersonSuggestion(groupID: groupID, personID: olaID, personName: "Ola", confidence: 0.6,
                                               sampledFaceCount: 1, matchedFaceCount: 1, targetGroupID: targetID)
        model.acceptKnownPersonSuggestion(suggestion)
        #expect(model.group(byID: targetID)?.faceIDs == [t.id])
        #expect(model.group(byID: groupID)?.name == "Ola")
        #expect(model.group(byID: groupID)?.knownPersonID == olaID)
    }

    @Test func mergingKeepsTheSourceGroupsNoAnswers() throws {
        let aID = UUID(), bID = UUID(), cID = UUID(), perID = UUID()
        let a = face(0, photo: "a", groupID: aID), b = face(5, photo: "b", groupID: bID)
        let c = face(60, photo: "c", groupID: cID)
        var source = FaceGroup(id: aID, name: nil, representativeFaceID: a.id, faceIDs: [a.id], userCreated: true)
        source.rejectedKnownPersonIDs = [perID]
        source.notSamePersonAsGroupIDs = [cID]
        let groups = [
            source,
            FaceGroup(id: bID, name: nil, representativeFaceID: b.id, faceIDs: [b.id], userCreated: true),
            FaceGroup(id: cID, name: nil, representativeFaceID: c.id, faceIDs: [c.id], userCreated: true),
        ]
        let model = model(groups: groups, faces: [a, b, c])
        model.mergeGroups(sourceID: aID, into: bID)
        let merged = try #require(model.group(byID: bID))
        #expect(merged.rejectedKnownPersonIDs == [perID])
        #expect(merged.notSamePersonAsGroupIDs == [cID])
    }

    @Test func undoIsNotOfferedOnceTheFaceDataChangedWithoutTheUser() throws {
        let groupID = UUID(), personID = UUID()
        let f = face(0, photo: "a", groupID: groupID)
        var group = FaceGroup(id: groupID, name: "Ola", representativeFaceID: f.id, faceIDs: [f.id])
        group.knownPersonID = personID
        group.autoNamedFromKnownPeople = true
        let model = model(groups: [group], faces: [f])
        model.rejectFaceReviewItem(try #require(model.faceReviewItems.first))
        #expect(model.lastFaceReviewStep != nil)

        // A scan result lands: undoing the old snapshot would drop it.
        var data = try #require(model.faceData)
        data.faces.append(face(90, photo: "new", groupID: groupID))
        model.faceData = data
        #expect(model.lastFaceReviewStep == nil)
        model.undoLastFaceReviewStep()
        #expect(model.faceData?.faces.count == 2)
    }

    // MARK: Jersey hints

    private func number(_ value: Int, on face: DetectedFace? = nil, photo: String, x: Double = 0.5,
                        name: String?, state: NumberClaimState? = nil) -> NumberDetection {
        NumberDetection(imageURL: face?.imageURL ?? folder.appendingPathComponent("\(photo).jpg"), number: value,
                        numberConfidence: 1, boundingBox: CGRect(x: x, y: 0.2, width: 0.05, height: 0.05),
                        associatedFaceID: face?.id, resolvedPlayerName: name, claimState: state)
    }

    @Test func theNumberUnderTheFaceComesFirstThenLookAlikesThenThePhotosOtherNumbers() throws {
        let groupID = UUID(), noraID = UUID(), otherID = UUID(), olaID = UUID(), perID = UUID()
        let f = face(0, photo: "a", groupID: groupID)
        let nora = face(40, photo: "a", groupID: noraID), other = face(80, photo: "a", groupID: otherID)
        let groups = [
            FaceGroup(id: groupID, name: nil, representativeFaceID: f.id, faceIDs: [f.id], userCreated: true),
            FaceGroup(id: noraID, name: "Nora", representativeFaceID: nora.id, faceIDs: [nora.id]),
            FaceGroup(id: otherID, name: nil, representativeFaceID: other.id, faceIDs: [other.id], userCreated: true),
        ]
        let model = model(groups: groups, faces: [f, nora, other])
        model.faceData?.numberDetections = [
            number(11, on: other, photo: "a", x: 0.1, name: "Silje"),
            number(26, photo: "a", x: 0.8, name: "Ingrid"),
            number(7, on: f, photo: "a", name: "Kari"),
            // Nora is already named on her own face in the photo, so her number isn't offered.
            number(10, photo: "a", x: 0.3, name: "Nora"),
            // Numbers in other photos and numbers the photographer rejected say nothing.
            number(9, photo: "b", name: "Mia"),
            number(5, photo: "a", x: 0.2, name: "Tone", state: .rejected),
        ]
        model.knownPersonSuggestions = [KnownPersonSuggestion(
            groupID: groupID, personID: olaID, personName: "Ola", confidence: 0.4,
            sampledFaceCount: 1, matchedFaceCount: 0,
            alternatives: [.init(personID: perID, personName: "Per", confidence: 0.38)]
        )]

        let item = try #require(model.faceReviewItems.first)
        #expect(item.alternatives.map(\.name) == ["Kari", "Per", "Ingrid", "Silje"])
        #expect(item.alternatives.map { $0.jersey?.number } == [7, nil, 26, 11])
        #expect(item.jerseyHints.map(\.source) == [.subject, .photo, .otherFace])
        #expect(item.jerseyAgreement == nil)

        // Picking the player is the same as typing their name: the group is named and Ola is
        // ruled out, in one undoable step.
        let kari = try #require(item.alternatives.first)
        model.chooseFaceReviewAlternative(kari, for: item)
        let named = try #require(model.group(byID: groupID))
        #expect(named.name == "Kari")
        #expect(named.rejectedKnownPersonIDs == [olaID])
        #expect(model.lastFaceReviewStep?.summary == "Named Kari")
        model.undoLastFaceReviewStep()
        #expect(model.group(byID: groupID)?.name == nil)
        #expect(model.faceReviewItems.first?.alternatives.first?.name == "Kari")
    }

    @Test func aNumberThatNamesTheSuggestedPersonAgreesInsteadOfBeingOffered() throws {
        let groupID = UUID(), olaID = UUID()
        let f = face(0, photo: "a", groupID: groupID)
        let group = FaceGroup(id: groupID, name: nil, representativeFaceID: f.id, faceIDs: [f.id], userCreated: true)
        let model = model(groups: [group], faces: [f])
        model.faceData?.numberDetections = [number(7, on: f, photo: "a", name: "ola")]
        model.knownPersonSuggestions = [KnownPersonSuggestion(
            groupID: groupID, personID: olaID, personName: "Ola", confidence: 0.6,
            sampledFaceCount: 1, matchedFaceCount: 1
        )]
        let item = try #require(model.faceReviewItems.first)
        #expect(item.jerseyAgreement?.number == 7)
        #expect(item.jerseyAgreement?.source == .subject)
        #expect(item.alternatives.isEmpty)
    }

    @Test func aPlayerWhoAlreadyHasAGroupGetsTheFaceMovedThere() throws {
        let noraID = UUID(), kariID = UUID()
        let a = face(0, photo: "a", groupID: noraID), b = face(5, photo: "b", groupID: noraID)
        let stray = face(30, photo: "c", groupID: noraID), k = face(60, photo: "d", groupID: kariID)
        let groups = [
            FaceGroup(id: noraID, name: "Nora", representativeFaceID: a.id, faceIDs: [a.id, b.id, stray.id]),
            FaceGroup(id: kariID, name: "Kari", representativeFaceID: k.id, faceIDs: [k.id]),
        ]
        let model = model(groups: groups, faces: [a, b, stray, k])
        let item = FaceRecognitionViewModel.FaceReviewItem(kind: .uncertainFace(
            faceID: stray.id, groupID: noraID, doubt: .weakResemblance
        ))
        model.chooseFaceReviewAlternative(.init(name: "Kari", target: .player), for: item)
        #expect(model.face(byID: stray.id)?.groupID == kariID)
        #expect(Set(model.group(byID: noraID)?.faceIDs ?? []) == [a.id, b.id])
    }

    @Test func aGroupRanksPlayersByHowManyOfItsFacesShowTheNumber() {
        let faces = (0..<3).map { face(Double($0), photo: "p\($0)", groupID: UUID()) }
        let numbers = [
            number(9, on: faces[0], photo: "p0", name: "Per"),
            number(7, on: faces[1], photo: "p1", name: "Kari"),
            number(7, on: faces[2], photo: "p2", name: "Kari"),
        ]
        let index = FaceRecognitionViewModel.JerseyClaimIndex(faces: faces, numbers: numbers) { _, _, name in
            name.map { [$0] } ?? []
        }
        let hints = FaceRecognitionViewModel.jerseyHints(
            subjectFaceIDs: faces.map(\.id), focusPhotoKey: faces[0].photoKey, index: index
        )
        #expect(hints.map(\.playerName) == ["Kari", "Per"])
        #expect(hints.map(\.faceCount) == [2, 1])
        // Each hint shows the number where it was read, in the card's photo when it can.
        #expect(hints.last?.imageURL == faces[0].imageURL)
    }

    @Test func numbersNotYetResolvedOrWornByBothTeamsNameEveryPlayerWhoWearsThem() throws {
        let groupID = UUID(), olaID = UUID()
        var f = face(0, photo: "a", groupID: groupID)
        // Read under the face during the scan; sports resolution hasn't run yet.
        f.jerseyNumber = 7
        f.jerseyNumberBox = CGRect(x: 0.5, y: 0.2, width: 0.05, height: 0.05)
        let group = FaceGroup(id: groupID, name: nil, representativeFaceID: f.id, faceIDs: [f.id], userCreated: true)
        let model = model(groups: [group], faces: [f])
        func team(_ name: String, _ player: String) -> Team {
            Team(name: name, primaryColor: TeamKitColor(r: 1, g: 0, b: 0), sport: .handball,
                 roster: [RosterPlayer(number: 7, playerName: player)])
        }
        model.matchRoster = MatchRoster(folderURL: folder, homeTeamSnapshot: team("Home", "Home Seven"),
                                        awayTeamSnapshot: team("Away", "Away Seven"), mode: .team)
        model.knownPersonSuggestions = [KnownPersonSuggestion(
            groupID: groupID, personID: olaID, personName: "Ola", confidence: 0.4,
            sampledFaceCount: 1, matchedFaceCount: 0
        )]
        #expect(model.faceReviewItems.first?.alternatives.map(\.name) == ["Home Seven", "Away Seven"])

        // Once the side is known, only that team's player.
        var data = try #require(model.faceData)
        data.faces[0].teamSide = .away
        model.faceData = data
        #expect(model.faceReviewItems.first?.alternatives.map(\.name) == ["Away Seven"])
    }

    // MARK: Card face frame

    /// A white 1000 px square photo with a red face at `top` pixels from its top.
    private func photo(faceTop: Int) -> (image: CGImage, faceRect: CGRect) {
        let context = CGContext(data: nil, width: 1000, height: 1000, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1000, height: 1000))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 450, y: 1000 - faceTop - 100, width: 100, height: 100))
        // Vision: normalised, origin at the bottom left.
        return (context.makeImage()!, CGRect(x: 0.45, y: Double(1000 - faceTop - 100) / 1000, width: 0.1, height: 0.1))
    }

    /// Whether the pixel `top` from the image's top is red rather than white.
    private func isRed(_ image: CGImage, x: Int, top: Int) -> Bool {
        let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
        let offset = top * image.width * 4 + x * 4
        return pixels[offset] > 200 && pixels[offset + 1] < 60
    }

    @Test func theCardsFaceFrameLeavesRoomForHairEarsAndShirt() throws {
        let (image, faceRect) = photo(faceTop: 300)
        let frame = try #require(NumberCropService.faceFrame(image: image, faceRect: faceRect, side: 220))
        #expect(frame.width == 220 && frame.height == 220)
        // 2.2 face lengths across: the face sits in the middle, half a face below the top.
        #expect(isRed(frame, x: 110, top: 100))
        #expect(!isRed(frame, x: 110, top: 20))   // the hairline
        #expect(!isRed(frame, x: 30, top: 100))   // an ear
        #expect(!isRed(frame, x: 110, top: 200))  // the shirt
    }

    @Test func atThePhotosEdgeTheFrameSlidesRatherThanShrinks() throws {
        let (image, faceRect) = photo(faceTop: 0)
        let frame = try #require(NumberCropService.faceFrame(image: image, faceRect: faceRect, side: 220))
        #expect(frame.width == 220 && frame.height == 220)
        // No room above the face, so it starts at the top, still at full size.
        #expect(isRed(frame, x: 110, top: 2))
        #expect(isRed(frame, x: 110, top: 97))
        #expect(!isRed(frame, x: 110, top: 104))
    }

    // MARK: Groups still to name

    @Test func unnamedGroupsFollowTheQuestionsMostFacesFirst() throws {
        let pairID = UUID(), soloID = UUID(), namedID = UUID(), blurryID = UUID(), leftOutID = UUID()
        let p1 = face(0, photo: "a", groupID: pairID), p2 = face(2, photo: "b", groupID: pairID)
        let solo = face(90, photo: "c", groupID: soloID)
        let named = face(180, photo: "d", groupID: namedID)
        let blurry = face(270, photo: "e", groupID: blurryID, quality: 0.01)
        let leftOut = face(45, photo: "f", groupID: leftOutID)
        var excluded = FaceGroup(id: leftOutID, name: nil, representativeFaceID: leftOut.id, faceIDs: [leftOut.id])
        excluded.excludedFromPersonShown = true
        let model = model(groups: [
            FaceGroup(id: soloID, name: nil, representativeFaceID: solo.id, faceIDs: [solo.id]),
            FaceGroup(id: pairID, name: nil, representativeFaceID: p1.id, faceIDs: [p1.id, p2.id]),
            FaceGroup(id: namedID, name: "Ola", representativeFaceID: named.id, faceIDs: [named.id]),
            FaceGroup(id: blurryID, name: nil, representativeFaceID: blurry.id, faceIDs: [blurry.id]),
            excluded,
        ], faces: [p1, p2, solo, named, blurry, leftOut])

        // The questions are unchanged; the groups to name come after them.
        #expect(model.faceReviewItems.isEmpty)
        let unnamed = model.unnamedReviewItems
        #expect(unnamed.map(\.kind) == [.unnamed(groupID: pairID), .unnamed(groupID: soloID)],
                "named, left-out and hidden-by-sharpness groups aren't offered")
        #expect(model.faceReviewQueue.map(\.id) == unnamed.map(\.id))
        #expect(unnamed.allSatisfy { $0.isUnnamedGroup && !$0.isAboutOneFace })
        #expect(model.faceReviewNaming(for: unnamed[0]) == .nameGroup)
    }

    @Test func namingAnUnnamedGroupNamesOrMergesItAndCanBeUndone() throws {
        let soloID = UUID(), otherID = UUID(), olaID = UUID()
        let solo = face(0, photo: "a", groupID: soloID)
        let other = face(90, photo: "b", groupID: otherID)
        let ola = face(180, photo: "c", groupID: olaID)
        let model = model(groups: [
            FaceGroup(id: soloID, name: nil, representativeFaceID: solo.id, faceIDs: [solo.id]),
            FaceGroup(id: otherID, name: nil, representativeFaceID: other.id, faceIDs: [other.id]),
            FaceGroup(id: olaID, name: "Ola", representativeFaceID: ola.id, faceIDs: [ola.id]),
        ], faces: [solo, other, ola])

        let first = try #require(model.unnamedReviewItems.first { $0.groupID == soloID })
        model.nameFaceReviewItem(first, name: "Kari")
        #expect(model.group(byID: soloID)?.name == "Kari")
        #expect(!model.unnamedReviewItems.contains { $0.groupID == soloID })
        #expect(model.lastFaceReviewStep?.summary == "Named Kari")

        model.undoLastFaceReviewStep()
        #expect(model.group(byID: soloID)?.name == nil)
        #expect(model.unnamedReviewItems.contains { $0.groupID == soloID })

        // A name another group has is that person: the group merges into it.
        let second = try #require(model.unnamedReviewItems.first { $0.groupID == otherID })
        model.nameFaceReviewItem(second, name: "ola")
        #expect(model.group(byID: olaID)?.faceIDs.contains(other.id) == true)
        #expect(model.group(byID: otherID) == nil)
    }

    @Test func leavingOutAnUnnamedGroupExcludesItFromPersonShown() throws {
        let groupID = UUID()
        let f = face(0, photo: "a", groupID: groupID)
        let model = model(groups: [FaceGroup(id: groupID, name: nil, representativeFaceID: f.id, faceIDs: [f.id])],
                          faces: [f])
        let item = try #require(model.unnamedReviewItems.first)
        model.acceptFaceReviewItem(item)
        #expect(model.unnamedReviewItems.count == 1, "there is nothing to say yes to; the answer is a name")

        model.rejectFaceReviewItem(item)
        #expect(model.group(byID: groupID)?.isExcludedFromPersonShown == true)
        #expect(model.unnamedReviewItems.isEmpty)
        model.undoLastFaceReviewStep()
        #expect(model.group(byID: groupID)?.isExcludedFromPersonShown == false)
    }
}
