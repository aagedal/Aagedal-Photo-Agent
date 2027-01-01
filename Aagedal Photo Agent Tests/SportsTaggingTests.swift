import Testing
import Foundation
import CoreGraphics
@testable import Aagedal_Photo_Agent

@Suite("Sports tagging models & detection")
struct SportsTaggingTests {

    // MARK: - Codable back-compat

    /// Legacy face_data.json (written before sports tagging) has no
    /// `numberDetections` and faces have no jersey fields. The extended models
    /// must still decode it, leaving the new fields nil.
    @Test("Legacy face data decodes without sports fields")
    func legacyFaceDataDecodes() throws {
        let face = DetectedFace(
            id: UUID(),
            imageURL: URL(fileURLWithPath: "/tmp/a.jpg"),
            faceRect: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2),
            featurePrintData: Data([1, 2, 3]),
            detectedAt: Date()
        )
        let folder = FolderFaceData(
            folderURL: URL(fileURLWithPath: "/tmp"),
            faces: [face],
            groups: [],
            lastScanDate: Date(),
            scanComplete: true
        )

        // JSONEncoder omits nil optionals, so the encoded form matches a legacy file.
        let encoded = try JSONEncoder().encode(folder)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["numberDetections"] == nil)
        #expect(object["activeLens"] == nil)
        #expect(object["lensStates"] == nil)
        let faceObjects = try #require(object["faces"] as? [[String: Any]])
        #expect(faceObjects.first?["jerseyNumber"] == nil)

        let decoded = try JSONDecoder().decode(FolderFaceData.self, from: encoded)
        #expect(decoded.faces.count == 1)
        #expect(decoded.numberDetections == nil)
        #expect(decoded.faces[0].jerseyNumber == nil)
        #expect(decoded.faces[0].teamSide == nil)
        #expect(decoded.currentLens == .face)

        // Files written before the lens rework carried a top-level `recognitionMode` key;
        // the current model (which dropped that field) must still decode them.
        var legacyObject = object
        legacyObject["recognitionMode"] = "vision"
        let legacyData = try JSONSerialization.data(withJSONObject: legacyObject)
        let legacyDecoded = try JSONDecoder().decode(FolderFaceData.self, from: legacyData)
        #expect(legacyDecoded.faces.count == 1)
    }

    @Test("Deleting jersey data keeps faces, groups and names")
    func removingJerseyDataKeepsFaces() {
        let url = URL(fileURLWithPath: "/tmp/match/a.jpg")
        let faceID = UUID(), groupID = UUID()
        let face = DetectedFace(
            id: faceID, imageURL: url,
            faceRect: CGRect(x: 0.2, y: 0.2, width: 0.2, height: 0.2),
            featurePrintData: Data([1]), groupID: groupID, detectedAt: Date(),
            jerseyNumber: 9, numberConfidence: 1, jerseyNumberBox: CGRect(x: 0.2, y: 0.5, width: 0.1, height: 0.1),
            jerseyColorRGB: ColorRGB(r: 1, g: 0, b: 0)
        )
        var group = FaceGroup(id: groupID, name: "Ada Hegerberg", representativeFaceID: faceID, faceIDs: [faceID])
        group.manualNumber = 14
        var number = NumberDetection(imageURL: url, number: 7, numberConfidence: 1,
                                     boundingBox: CGRect(x: 0.6, y: 0.5, width: 0.1, height: 0.1))
        number.claimState = .confirmed
        var data = FolderFaceData(
            folderURL: URL(fileURLWithPath: "/tmp/match"), faces: [face], groups: [group],
            lastScanDate: Date(), scanComplete: true, numberDetections: [number], activeLens: .sports
        )
        data.faces[0].teamSide = .home

        #expect(FaceRecognitionViewModel.wasScannedForJerseys(data))
        let cleaned = FaceRecognitionViewModel.removingJerseyData(from: data)
        #expect(cleaned.numberDetections == nil)
        #expect(cleaned.faces.count == 1)
        #expect(cleaned.faces[0].id == faceID)
        #expect(cleaned.faces[0].featurePrintData == Data([1]))
        #expect(cleaned.faces[0].jerseyNumber == nil)
        #expect(cleaned.faces[0].jerseyNumberBox == nil)
        #expect(cleaned.faces[0].jerseyColorRGB == nil)
        #expect(cleaned.faces[0].teamSide == nil)
        #expect(cleaned.groups.map(\.name) == ["Ada Hegerberg"])
        #expect(cleaned.groups[0].manualNumber == 14)
        #expect(cleaned.currentLens == .face)
        #expect(!FaceRecognitionViewModel.wasScannedForJerseys(cleaned))
    }

    // MARK: - Jersey merge plan (Sports lens assist)

    private func numberedFace(number: Int?, color: ColorRGB?) -> DetectedFace {
        DetectedFace(
            id: UUID(),
            imageURL: URL(fileURLWithPath: "/tmp/a.jpg"),
            faceRect: CGRect(x: 0.1, y: 0.5, width: 0.2, height: 0.2),
            featurePrintData: Data([1]),
            detectedAt: Date(),
            jerseyNumber: number,
            jerseyColorRGB: color
        )
    }

    private func group(of faces: [DetectedFace], name: String? = nil) -> FaceGroup {
        FaceGroup(id: UUID(), name: name, representativeFaceID: faces[0].id, faceIDs: faces.map(\.id))
    }

    @MainActor
    @Test("Same number with agreeing colours merges toward the named group; conflicts never merge")
    func jerseyMergePlanRules() {
        let red = ColorRGB(r: 0.8, g: 0.1, b: 0.1)
        let alsoRed = ColorRGB(r: 0.75, g: 0.15, b: 0.12)
        let white = ColorRGB(r: 0.95, g: 0.95, b: 0.95)

        // Two groups of the same red #9 player — one named. Should merge into the named one.
        let named9 = [numberedFace(number: 9, color: red), numberedFace(number: nil, color: nil)]
        let unnamed9 = [numberedFace(number: 9, color: alsoRed)]
        // A white #9 on the other team must NOT merge with the red #9.
        let otherTeam9 = [numberedFace(number: 9, color: white)]
        // A group with conflicting member numbers never participates.
        let mixed = [numberedFace(number: 4, color: red), numberedFace(number: 7, color: red)]
        // Same number but no sampled colour on either side: too risky, no merge.
        let colorless9a = [numberedFace(number: 19, color: nil)]
        let colorless9b = [numberedFace(number: 19, color: nil)]

        let groups = [
            group(of: named9, name: "Erling Braut Haaland"),
            group(of: unnamed9),
            group(of: otherTeam9),
            group(of: mixed),
            group(of: colorless9a),
            group(of: colorless9b)
        ]
        let faces = (named9 + unnamed9 + otherTeam9 + mixed + colorless9a + colorless9b)

        let plan = FaceRecognitionViewModel.jerseyMergePlan(groups: groups, faces: faces)

        #expect(plan.count == 1)
        #expect(plan.first?.source == groups[1].id)
        #expect(plan.first?.target == groups[0].id)
    }

    @MainActor
    @Test("Differently named groups sharing a number never merge")
    func jerseyMergePlanRespectsNames() {
        let red = ColorRGB(r: 0.8, g: 0.1, b: 0.1)
        let faces1 = [numberedFace(number: 7, color: red)]
        let faces2 = [numberedFace(number: 7, color: red)]
        let groups = [
            group(of: faces1, name: "Player A"),
            group(of: faces2, name: "Player B")
        ]
        let plan = FaceRecognitionViewModel.jerseyMergePlan(groups: groups, faces: faces1 + faces2)
        #expect(plan.isEmpty)
    }

    // MARK: - Number claims: confirm-before-write + auto-confirm

    /// A two-team match: home #9 Haaland (red), away #9 Smith (white).
    private func twoTeamMatch() -> MatchRoster {
        let home = Team(name: "City", primaryColor: TeamKitColor(r: 0.5, g: 0.7, b: 0.95),
                        roster: [RosterPlayer(number: 9, playerName: "Erling Haaland")])
        let away = Team(name: "United", primaryColor: TeamKitColor(r: 0.95, g: 0.95, b: 0.95),
                        roster: [RosterPlayer(number: 9, playerName: "Kelly Smith")])
        return MatchRoster(folderURL: URL(fileURLWithPath: "/tmp"),
                           homeTeamID: home.id, awayTeamID: away.id,
                           homeTeamSnapshot: home, awayTeamSnapshot: away)
    }

    private func standaloneNumber(_ n: Int, url: String, side: TeamSide?, state: NumberClaimState? = nil) -> NumberDetection {
        NumberDetection(imageURL: URL(fileURLWithPath: url), number: n, numberConfidence: 0.9,
                        boundingBox: CGRect(x: 0.4, y: 0.4, width: 0.05, height: 0.08),
                        teamSide: side, claimState: state)
    }

    @MainActor
    @Test("A number with no corroborating face stays suggested — never auto-written")
    func numberOnlyStaysSuggested() {
        let match = twoTeamMatch()
        let det = standaloneNumber(9, url: "/tmp/a.jpg", side: .home)
        let result = FaceRecognitionViewModel.reconcileNumberClaims(
            faces: [], groups: [], existing: [det],
            resolver: PlayerResolver(), match: match,
            sideForColor: { _ in nil }, displayName: { $0.playerName }
        )
        let claim = try! #require(result.numbers.first)
        #expect(claim.resolvedPlayerName == "Erling Haaland")
        #expect(claim.effectiveClaimState == .suggested)
    }

    @MainActor
    @Test("A number auto-confirms when an independently named face in the same photo agrees")
    func autoConfirmOnAgreement() {
        let match = twoTeamMatch()
        let url = URL(fileURLWithPath: "/tmp/a.jpg")
        // A face already identified (by face recognition / user) as Haaland in the same image.
        let groupID = UUID()
        var face = numberedFace(number: nil, color: nil)
        face = DetectedFace(id: face.id, imageURL: url, faceRect: face.faceRect,
                            featurePrintData: Data([1]), groupID: groupID, detectedAt: Date())
        let group = FaceGroup(id: groupID, name: "Erling Haaland", representativeFaceID: face.id, faceIDs: [face.id])
        let det = NumberDetection(imageURL: url, number: 9, numberConfidence: 0.9,
                                  boundingBox: CGRect(x: 0.4, y: 0.4, width: 0.05, height: 0.08), teamSide: .home)

        let result = FaceRecognitionViewModel.reconcileNumberClaims(
            faces: [face], groups: [group], existing: [det],
            resolver: PlayerResolver(), match: match,
            sideForColor: { _ in nil }, displayName: { $0.playerName }
        )
        #expect(result.numbers.first?.effectiveClaimState == .confirmed)
    }

    @MainActor
    @Test("A disagreeing face does not auto-confirm a number — both can be in frame")
    func disagreeingFaceDoesNotConfirm() {
        let match = twoTeamMatch()
        let url = URL(fileURLWithPath: "/tmp/a.jpg")
        // The recognised face is Haaland, but the loose number reads as the away #9 (Smith).
        let groupID = UUID()
        let face = DetectedFace(id: UUID(), imageURL: url, faceRect: CGRect(x: 0, y: 0, width: 0.2, height: 0.2),
                                featurePrintData: Data([1]), groupID: groupID, detectedAt: Date())
        let group = FaceGroup(id: groupID, name: "Erling Haaland", representativeFaceID: face.id, faceIDs: [face.id])
        let det = standaloneNumber(9, url: "/tmp/a.jpg", side: .away)

        let result = FaceRecognitionViewModel.reconcileNumberClaims(
            faces: [face], groups: [group], existing: [det],
            resolver: PlayerResolver(), match: match,
            sideForColor: { _ in nil }, displayName: { $0.playerName }
        )
        let claim = try! #require(result.numbers.first)
        #expect(claim.resolvedPlayerName == "Kelly Smith")
        #expect(claim.effectiveClaimState == .suggested)
    }

    @MainActor
    @Test("Rejected claims stay rejected across re-resolution")
    func rejectedIsSticky() {
        let match = twoTeamMatch()
        let det = standaloneNumber(9, url: "/tmp/a.jpg", side: .home, state: .rejected)
        let result = FaceRecognitionViewModel.reconcileNumberClaims(
            faces: [], groups: [], existing: [det],
            resolver: PlayerResolver(), match: match,
            sideForColor: { _ in nil }, displayName: { $0.playerName }
        )
        #expect(result.numbers.first?.effectiveClaimState == .rejected)
    }

    @MainActor
    @Test("Confirmed claim drops back to suggested when its resolved name changes (side flip)")
    func confirmedResetsOnNameChange() {
        let match = twoTeamMatch()
        // Previously confirmed as the home #9 (Haaland) — now the side flips to away (Smith).
        var det = standaloneNumber(9, url: "/tmp/a.jpg", side: .away, state: .confirmed)
        det.resolvedPlayerName = "Erling Haaland"
        let result = FaceRecognitionViewModel.reconcileNumberClaims(
            faces: [], groups: [], existing: [det],
            resolver: PlayerResolver(), match: match,
            sideForColor: { _ in nil }, displayName: { $0.playerName }
        )
        let claim = try! #require(result.numbers.first)
        #expect(claim.resolvedPlayerName == "Kelly Smith")
        #expect(claim.effectiveClaimState == .suggested)
    }

    @MainActor
    @Test("Face-attached numbers are promoted to first-class claims")
    func faceAttachedNumbersBecomeClaims() {
        let match = twoTeamMatch()
        let url = URL(fileURLWithPath: "/tmp/a.jpg")
        var face = DetectedFace(id: UUID(), imageURL: url, faceRect: CGRect(x: 0, y: 0, width: 0.2, height: 0.2),
                                featurePrintData: Data([1]), detectedAt: Date())
        face.jerseyNumber = 9
        face.numberConfidence = 0.8
        face.jerseyColorRGB = ColorRGB(r: 0.5, g: 0.7, b: 0.95)
        let result = FaceRecognitionViewModel.reconcileNumberClaims(
            faces: [face], groups: [], existing: [],
            resolver: PlayerResolver(), match: match,
            sideForColor: { _ in .home }, displayName: { $0.playerName }
        )
        #expect(result.numbers.count == 1)
        #expect(result.numbers.first?.associatedFaceID == face.id)
        #expect(result.numbers.first?.resolvedPlayerName == "Erling Haaland")
    }

    // MARK: - Bib / event mode

    @MainActor
    @Test("Event mode resolves a bib directly from the single startlist, never ambiguous")
    func eventModeResolvesBib() {
        let startlist = Team(name: "Oslo Marathon", primaryColor: TeamKitColor(r: 0, g: 0, b: 0),
                             roster: [RosterPlayer(number: 21, playerName: "Jakob Ingebrigtsen")])
        let match = MatchRoster(folderURL: URL(fileURLWithPath: "/tmp"),
                                homeTeamID: startlist.id, homeTeamSnapshot: startlist,
                                mode: .event, clusterMappingConfirmed: true)
        #expect(match.isReady)
        #expect(match.effectiveMode == .event)

        // No side, no colour — bib mode resolves by number alone.
        let det = standaloneNumber(21, url: "/tmp/a.jpg", side: nil)
        let result = FaceRecognitionViewModel.reconcileNumberClaims(
            faces: [], groups: [], existing: [det],
            resolver: PlayerResolver(), match: match,
            sideForColor: { _ in nil }, displayName: { $0.playerName }
        )
        let claim = try! #require(result.numbers.first)
        #expect(claim.resolvedPlayerName == "Jakob Ingebrigtsen")
        #expect(claim.effectiveClaimState == .suggested)
        #expect(result.ambiguous.isEmpty)
    }

    @MainActor
    @Test("One team configured (no away) still resolves its own numbers; isReady is true")
    func singleTeamResolves() {
        let home = Team(name: "Landslaget", primaryColor: TeamKitColor(r: 0.85, g: 0.84, b: 0.87),
                        roster: [RosterPlayer(number: 10, playerName: "Martin Ødegaard")])
        let match = MatchRoster(folderURL: URL(fileURLWithPath: "/tmp"),
                                homeTeamID: home.id, homeTeamSnapshot: home)
        #expect(match.isReady)
        #expect(!match.hasBothTeams)

        // No side, no colour (single-team path) — resolves the number on the only team.
        let det = standaloneNumber(10, url: "/tmp/a.jpg", side: nil)
        let result = FaceRecognitionViewModel.reconcileNumberClaims(
            faces: [], groups: [], existing: [det],
            resolver: PlayerResolver(), match: match,
            sideForColor: { _ in nil }, displayName: { $0.playerName }
        )
        let claim = try! #require(result.numbers.first)
        #expect(claim.resolvedPlayerName == "Martin Ødegaard")
        #expect(claim.effectiveClaimState == .suggested)   // still needs confirmation
    }

    @Test("Legacy match roster (no mode) decodes as a team match")
    func legacyMatchRosterDefaultsToTeam() throws {
        let team = Team(name: "A", primaryColor: TeamKitColor(r: 1, g: 0, b: 0))
        let roster = MatchRoster(folderURL: URL(fileURLWithPath: "/tmp"),
                                 homeTeamSnapshot: team, awayTeamSnapshot: team)
        let encoded = try JSONEncoder().encode(roster)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["mode"] == nil)
        let decoded = try JSONDecoder().decode(MatchRoster.self, from: encoded)
        #expect(decoded.effectiveMode == .team)
    }

    // MARK: - Team emblem

    @Test("Team emblems round-trip, and teams without one encode exactly as before")
    func teamEmblemCoding() throws {
        let plain = Team(name: "Norge", primaryColor: TeamKitColor(r: 0.7, g: 0.1, b: 0.2))
        let plainJSON = try #require(String(data: JSONEncoder().encode(plain), encoding: .utf8))
        #expect(!plainJSON.contains("emblem"))
        #expect(try JSONDecoder().decode(Team.self, from: Data(plainJSON.utf8)).emblem == nil)

        var flagged = plain
        flagged.emblem = TeamEmblem(layout: .borderedNordicCross, colors: [
            TeamKitColor(r: 0.73, g: 0.05, b: 0.18), TeamKitColor(r: 1, g: 1, b: 1), TeamKitColor(r: 0, g: 0.13, b: 0.36),
        ])
        let decoded = try JSONDecoder().decode(Team.self, from: JSONEncoder().encode(flagged))
        #expect(decoded.emblem == flagged.emblem)
        // Sharing keeps it.
        #expect(TeamLibraryBundle.sanitizedForSharing(flagged).emblem == flagged.emblem)
    }

    @Test("Every emblem layout paints with the colours it declares")
    func emblemLayoutsUseTheirColours() {
        for layout in TeamEmblem.Layout.allCases {
            let emblem = TeamEmblem(layout: layout, colors: [TeamKitColor(r: 1, g: 0, b: 0)])
            #expect(emblem.resolvedColors.count == layout.colorCount)
            let used = Set(emblem.shapes.map(\.colorIndex))
            #expect(used == Set(0..<layout.colorCount), "\(layout)")
            // The first shape covers the whole flag, so no corner is ever left unpainted.
            if case .rect(0, 0, 1, 1) = emblem.shapes.first?.shape {} else { Issue.record("\(layout) has no background") }
        }
        // More than three colours are dropped.
        #expect(TeamEmblem(layout: .solid, colors: Array(repeating: TeamKitColor(r: 0, g: 0, b: 0), count: 5)).colors.count == 3)
    }

    // MARK: - Review queue held order

    @MainActor
    @Test("Held review order keeps a re-sorted card in place, drops decided ones, slots new ones in")
    func heldReviewOrder() {
        typealias Group = FaceRecognitionViewModel.SportsReviewPhotoGroup
        func item(_ n: Int, _ url: String, _ reason: FaceRecognitionViewModel.SportsReviewReason = .numberOnly)
            -> FaceRecognitionViewModel.SportsReviewItem {
            .init(detection: standaloneNumber(n, url: url, side: .home), reason: reason)
        }
        let a = item(7, "/tmp/a.jpg"), b = item(9, "/tmp/b.jpg"), c = item(1, "/tmp/c.jpg", .notOnTeamSheet)
        let before = [Group(imageURL: a.detection.imageURL, items: [a]),
                      Group(imageURL: b.detection.imageURL, items: [b]),
                      Group(imageURL: c.detection.imageURL, items: [c], isOnTeamSheet: false)]
        let held = Group.layout(of: before)

        // a was corrected to a number nobody wears, so the live queue sorts it after c.
        var corrected = a.detection
        corrected.number = 37
        let a2 = FaceRecognitionViewModel.SportsReviewItem(detection: corrected, reason: .notOnTeamSheet)
        let live = [Group(imageURL: b.detection.imageURL, items: [b]),
                    Group(imageURL: c.detection.imageURL, items: [c], isOnTeamSheet: false),
                    Group(imageURL: a.detection.imageURL, items: [a2], isOnTeamSheet: false)]
        let shown = Group.arranged(live, holding: held)
        #expect(shown.flatMap(\.items).map(\.id) == [a.id, b.id, c.id])
        #expect(shown.first?.items.first?.detection.number == 37)
        #expect(Set(shown.map(\.id)).count == shown.count)

        // b decided, and a new number arrived in d, which sorts ahead of c.
        let d = item(4, "/tmp/d.jpg")
        let later = [Group(imageURL: d.detection.imageURL, items: [d]),
                     Group(imageURL: c.detection.imageURL, items: [c], isOnTeamSheet: false),
                     Group(imageURL: a.detection.imageURL, items: [a2], isOnTeamSheet: false)]
        #expect(Group.arranged(later, holding: held).flatMap(\.items).map(\.id) == [a.id, d.id, c.id])
    }

    // MARK: - Jersey OCR parsing & dedup

    @Test("Jersey OCR parsing tolerates one junk character, rejects boards and dates")
    func jerseyNumberParsing() {
        #expect(JerseyDetectionService.parseJerseyNumber("14") == 14)
        #expect(JerseyDetectionService.parseJerseyNumber(" 7 ") == 7)
        // Stylised kit fonts often read with one junk character: "c17", "d7".
        #expect(JerseyDetectionService.parseJerseyNumber("c17") == 17)
        #expect(JerseyDetectionService.parseJerseyNumber("d7") == 7)
        #expect(JerseyDetectionService.parseJerseyNumber("#9") == 9)
        // Sponsor boards, dates, scoreboards must not become numbers.
        #expect(JerseyDetectionService.parseJerseyNumber("TO26") == nil)
        #expect(JerseyDetectionService.parseJerseyNumber("07.06.2026") == nil)
        #expect(JerseyDetectionService.parseJerseyNumber("026") == nil)
        #expect(JerseyDetectionService.parseJerseyNumber("100") == nil)
        #expect(JerseyDetectionService.parseJerseyNumber("ROAD") == nil)
        #expect(JerseyDetectionService.parseJerseyNumber("") == nil)
    }

    @Test("Coinciding reads collapse to the two-digit number; separate numbers survive")
    func dedupPartialReads() {
        // "4" read inside the same printed "14" (overlapping tile passes).
        let full = JerseyDetectionService.RawNumber(
            value: 14, confidence: 1.0,
            box: CGRect(x: 0.30, y: 0.36, width: 0.025, height: 0.035), color: nil
        )
        let partial = JerseyDetectionService.RawNumber(
            value: 4, confidence: 1.0,
            box: CGRect(x: 0.312, y: 0.36, width: 0.012, height: 0.035), color: nil
        )
        // A genuine #7 on a different player elsewhere in the frame.
        let other = JerseyDetectionService.RawNumber(
            value: 7, confidence: 1.0,
            box: CGRect(x: 0.53, y: 0.54, width: 0.02, height: 0.03), color: nil
        )
        // The same #7 seen again by an overlapping tile, slightly shifted.
        let duplicate = JerseyDetectionService.RawNumber(
            value: 7, confidence: 0.5,
            box: CGRect(x: 0.532, y: 0.541, width: 0.02, height: 0.03), color: nil
        )

        let merged = JerseyDetectionService.deduplicate([partial, duplicate, full, other])
        #expect(merged.count == 2)
        #expect(Set(merged.map(\.value)) == Set([14, 7]))
        // The higher-confidence read of the #7 wins.
        #expect(merged.first { $0.value == 7 }?.confidence == 1.0)
    }

    @Test("Lens state and active lens round-trip; Face lens derives from canonical groups")
    func lensStateRoundTrip() throws {
        let face = DetectedFace(
            id: UUID(),
            imageURL: URL(fileURLWithPath: "/tmp/a.jpg"),
            faceRect: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2),
            featurePrintData: Data([1, 2, 3]),
            detectedAt: Date()
        )
        let faceGroup = FaceGroup(id: UUID(), name: nil, representativeFaceID: face.id, faceIDs: [face.id])
        var folder = FolderFaceData(
            folderURL: URL(fileURLWithPath: "/tmp"),
            faces: [face],
            groups: [faceGroup],
            lastScanDate: Date(),
            scanComplete: true
        )

        #expect(folder.currentLens == .face)
        #expect(folder.lensState(for: .face).status == .complete)
        #expect(folder.groups(for: .face).count == 1)
        #expect(folder.lensState(for: .expression).status == .notStarted)
        #expect(folder.groups(for: .expression).isEmpty)

        let expressionGroup = FaceGroup(id: UUID(), name: nil, representativeFaceID: face.id, faceIDs: [face.id])
        folder.setLensState(
            FaceLensState(groups: [expressionGroup], status: .complete, embeddingVersion: 1, lastUpdated: Date()),
            for: .expression
        )
        folder.activeLens = .expression

        let decoded = try JSONDecoder().decode(FolderFaceData.self, from: try JSONEncoder().encode(folder))
        #expect(decoded.currentLens == .expression)
        #expect(decoded.lensState(for: .expression).status == .complete)
        #expect(decoded.groups(for: .expression).map(\.id) == [expressionGroup.id])
        #expect(decoded.groups(for: .face).map(\.id) == [faceGroup.id])
        #expect(decoded.lensState(for: .redCarpet).status == .notStarted)
    }

    @Test("Enriched face and standalone number round-trip")
    func enrichedRoundTrip() throws {
        var face = DetectedFace(
            id: UUID(),
            imageURL: URL(fileURLWithPath: "/tmp/a.jpg"),
            faceRect: CGRect(x: 0, y: 0, width: 0.2, height: 0.2),
            featurePrintData: Data([9]),
            detectedAt: Date()
        )
        face.jerseyNumber = 9
        face.numberConfidence = 0.81
        face.jerseyColorRGB = ColorRGB(r: 0.8, g: 0.1, b: 0.1)
        face.teamSide = .away

        let number = NumberDetection(
            imageURL: URL(fileURLWithPath: "/tmp/b.jpg"),
            number: 7,
            numberConfidence: 0.6,
            boundingBox: CGRect(x: 0.4, y: 0.4, width: 0.1, height: 0.15),
            jerseyColorRGB: ColorRGB(r: 0.95, g: 0.95, b: 0.95),
            teamSide: .home,
            resolvedPlayerName: "Hansen"
        )
        let folder = FolderFaceData(
            folderURL: URL(fileURLWithPath: "/tmp"),
            faces: [face],
            groups: [],
            lastScanDate: Date(),
            scanComplete: true,
            numberDetections: [number]
        )

        let data = try JSONEncoder().encode(folder)
        let decoded = try JSONDecoder().decode(FolderFaceData.self, from: data)
        #expect(decoded.faces[0].jerseyNumber == 9)
        #expect(decoded.faces[0].teamSide == .away)
        #expect(decoded.numberDetections?.first?.number == 7)
        #expect(decoded.numberDetections?.first?.resolvedPlayerName == "Hansen")
    }

    @Test("Team round-trips with roster and known-person link")
    func teamRoundTrip() throws {
        let team = Team(
            name: "Brann",
            primaryColor: TeamKitColor(r: 0.8, g: 0.1, b: 0.1),
            secondaryColor: TeamKitColor(r: 0.95, g: 0.95, b: 0.95),
            goalkeeperColor: TeamKitColor(r: 0.1, g: 0.8, b: 0.2),
            sport: .football,
            roster: [RosterPlayer(number: 9, playerName: "Riise", knownPersonID: UUID())]
        )
        let data = try JSONEncoder().encode(team)
        let decoded = try JSONDecoder().decode(Team.self, from: data)
        #expect(decoded.name == "Brann")
        #expect(decoded.roster.count == 1)
        #expect(decoded.roster[0].knownPersonID != nil)
        #expect(decoded.secondaryColor != nil)
        #expect(decoded.goalkeeperColor != nil)
        #expect(decoded.effectiveSport == .football)
        #expect(decoded.kitColors.count == 3)
        #expect(decoded.player(forNumber: 9)?.playerName == "Riise")
    }

    @Test("Roster paste accepts sheet formats, ignores headers, and preserves known-person links")
    func rosterPasteImport() {
        let personID = UUID()
        let existing = [
            RosterPlayer(number: 9, playerName: "Old Name", knownPersonID: personID),
            RosterPlayer(number: 11, playerName: "Existing")
        ]
        let imported = RosterTextImporter.merge(
            "No. Player\n9, Ada Updated\n7\tGrace Hopper\n12 Alan Turing\ninvalid\n",
            into: existing
        )

        #expect(imported.map(\.number) == [7, 9, 11, 12])
        #expect(imported.first { $0.number == 9 }?.playerName == "Ada Updated")
        #expect(imported.first { $0.number == 9 }?.knownPersonID == personID)
    }

    @Test("Sports caption number uses only confirmed or identity-backed values")
    func sportsCaptionNumberTrustBoundary() {
        let imageURL = URL(fileURLWithPath: "/tmp/sports-caption.jpg")
        let personID = UUID()
        let face = DetectedFace(
            id: UUID(), imageURL: imageURL,
            faceRect: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2),
            featurePrintData: Data([1]), groupID: nil, detectedAt: Date()
        )
        var identifiedGroup = FaceGroup(
            id: UUID(), name: "Roster Alias", representativeFaceID: face.id, faceIDs: [face.id]
        )
        identifiedGroup.knownPersonID = personID
        var groupedFace = face
        groupedFace.groupID = identifiedGroup.id
        let confirmed = NumberDetection(
            imageURL: imageURL, number: 9, numberConfidence: 0.9,
            boundingBox: .zero, claimState: .confirmed
        )
        let suggestion = NumberDetection(
            imageURL: imageURL, number: 88, numberConfidence: 0.9,
            boundingBox: .zero, claimState: .suggested
        )
        let data = FolderFaceData(
            folderURL: imageURL.deletingLastPathComponent(), faces: [groupedFace],
            groups: [identifiedGroup], lastScanDate: Date(), scanComplete: true,
            numberDetections: [confirmed, suggestion]
        )
        let team = Team(
            name: "Team", primaryColor: TeamKitColor(r: 1, g: 0, b: 0),
            roster: [RosterPlayer(number: 7, playerName: "Different Display", knownPersonID: personID)]
        )
        let match = MatchRoster(
            folderURL: data.folderURL, homeTeamID: team.id, homeTeamSnapshot: team
        )

        #expect(SportsCaptionNumberResolver.value(for: imageURL, faceData: data, match: match) == "7, 9")

        identifiedGroup.excludedFromPersonShown = true
        var excludedData = data
        excludedData.groups = [identifiedGroup]
        #expect(SportsCaptionNumberResolver.value(for: imageURL, faceData: excludedData, match: match) == "9")
    }

    @Test("Known-person and referee exclusion group fields are migration-safe")
    func sportsGroupBridgeRoundTrip() throws {
        let id = UUID()
        var group = FaceGroup(id: UUID(), name: "Player", representativeFaceID: UUID(), faceIDs: [])
        group.knownPersonID = id
        group.excludedFromPersonShown = true
        let decoded = try JSONDecoder().decode(FaceGroup.self, from: JSONEncoder().encode(group))
        #expect(decoded.knownPersonID == id)
        #expect(decoded.isExcludedFromPersonShown)

        let legacyJSON = "{\"id\":\"\(UUID().uuidString)\",\"representativeFaceID\":\"\(UUID().uuidString)\",\"faceIDs\":[]}"
        let legacy = try JSONDecoder().decode(FaceGroup.self, from: Data(legacyJSON.utf8))
        #expect(legacy.knownPersonID == nil)
        #expect(!legacy.isExcludedFromPersonShown)
    }

    @Test("Excluded non-player groups cannot corroborate a Sports number claim")
    func excludedGroupDoesNotConfirmClaim() {
        let imageURL = URL(fileURLWithPath: "/tmp/referee.jpg")
        var face = numberedFace(number: 4, color: nil)
        face.imageURL = imageURL
        var referee = group(of: [face], name: "Player Four")
        referee.excludedFromPersonShown = true
        face.groupID = referee.id
        let names = FaceRecognitionViewModel.independentFaceNamesByURL(
            faces: [face], groups: [referee]
        )
        #expect(names[imageURL] == nil)
    }

    // MARK: - Colour sampling

    @Test("sampleDominantColor recovers a solid jersey colour")
    func sampleSolidColour() throws {
        let image = Self.solidImage(r: 0.82, g: 0.10, b: 0.12)
        let service = JerseyDetectionService()
        let color = try #require(service.sampleDominantColor(in: image, near: CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2)))
        #expect(color.r > 0.6)
        #expect(color.g < 0.35)
        #expect(color.b < 0.35)
    }

    @Test("materializeCrop clamps out-of-bounds rects and produces a tightly-strided standalone tile")
    func materializeCropProducesTightlyStridedTile() throws {
        let parent = Self.solidImage(r: 0.2, g: 0.4, b: 0.8, size: 512)
        // Bottom-right tile extending slightly past the parent bounds (the exact class of
        // virtual CGImage.cropping(to:) sub-image that crashed CIImage SurfaceApplyPlaneBlock).
        let bottomRightRect = CGRect(x: 380.4, y: 380.4, width: 140, height: 140)
        let result = try #require(JerseyDetectionService.materializeCrop(from: parent, pixelRect: bottomRightRect))
        #expect(result.clampedPixelRect == CGRect(x: 380, y: 380, width: 132, height: 132))
        #expect(result.image.width == 132)
        #expect(result.image.height == 132)
        // Tight bitmap stride must be much smaller than the parent's 512*4 = 2048 bytesPerRow.
        #expect(result.image.bytesPerRow < parent.bytesPerRow)
    }

    @Test("Jersey-enabled scan defaults active lens to Sports while face-only scan preserves existing lens")
    func defaultLensForScanSelectsSportsWhenJerseyEnabled() {
        #expect(
            FaceRecognitionViewModel.defaultLensForScan(
                includeJerseyNumbers: true,
                existingLens: nil,
                sportsLensEnabled: true
            ) == .sports
        )
        #expect(
            FaceRecognitionViewModel.defaultLensForScan(
                includeJerseyNumbers: true,
                existingLens: .face,
                sportsLensEnabled: true
            ) == .sports
        )
        #expect(
            FaceRecognitionViewModel.defaultLensForScan(
                includeJerseyNumbers: false,
                existingLens: .face,
                sportsLensEnabled: true
            ) == .face
        )
        #expect(
            FaceRecognitionViewModel.defaultLensForScan(
                includeJerseyNumbers: false,
                existingLens: nil,
                sportsLensEnabled: true
            ) == nil
        )
    }

    @Test("NumberCropService.contextCrop includes wider context around the number and accurate highlight rect")
    func contextCropIncludesWiderContextAndHighlightRect() throws {
        let image = Self.solidImage(r: 0.1, g: 0.2, b: 0.6, size: 1000)
        let numberBox = CGRect(x: 0.45, y: 0.40, width: 0.06, height: 0.06)

        let tight = try #require(NumberCropService.crop(image: image, box: numberBox))
        let wide = try #require(NumberCropService.contextCrop(image: image, box: numberBox))

        // Wider context crop must show substantially more surrounding jersey/body than the tight thumbnail.
        #expect(wide.image.width > tight.width * 2)
        #expect(wide.image.height > tight.height * 2)
        // Highlight rect sits cleanly inside the returned crop, biased slightly below vertical centre
        // because extra headroom is reserved above for player name & face.
        #expect(wide.highlightRect.minX > 0 && wide.highlightRect.maxX < 1)
        #expect(wide.highlightRect.minY > 0 && wide.highlightRect.maxY < 1)
        #expect(wide.highlightRect.midY > 0.5)
    }

    private static func solidImage(r: Double, g: Double, b: Double, size: Int = 64) -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(red: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        return context.makeImage()!
    }
}

@Suite("Match roster filesystem boundary")
struct MatchRosterServiceTests {
    @Test("load preserves caller task context on its Dispatch worker")
    @MainActor
    func loadRunsOffMainActor() async throws {
        let folderURL = URL(fileURLWithPath: "/virtual/match")
        let teamID = UUID()
        let roster = MatchRoster(folderURL: folderURL, homeTeamID: teamID)
        let encoded = try JSONEncoder().encode(roster)
        let queue = DispatchSerialQueue(label: "test.match-roster.load")
        let probe = MatchRosterFileIOProbe(readData: encoded, checkContext: contextCheck(queue))
        let service = MatchRosterService(fileIO: probe.fileIO, filesystemQueue: queue)
        let requestID = UUID()

        let result = await MatchRosterExecutorContext.$marker.withValue("match-roster") {
            await service.load(for: folderURL, requestID: requestID)
        }

        guard case .loaded(let snapshot) = result else {
            Issue.record("Expected a loaded roster snapshot")
            return
        }
        #expect(snapshot.requestID == requestID)
        #expect(snapshot.folderURL == folderURL)
        #expect(snapshot.roster?.homeTeamID == teamID)
        #expect(snapshot.sourceByteCount == encoded.count)
        #expect(!probe.ranOnMainThread)
    }

    @Test("pre-cancellation avoids every filesystem mutation")
    func preCancelledSave() async throws {
        let folderURL = URL(fileURLWithPath: "/virtual/match")
        let roster = MatchRoster(folderURL: folderURL)
        let probe = MatchRosterFileIOProbe()
        let service = MatchRosterService(fileIO: probe.fileIO)
        let requestID = UUID()
        let task = Task {
            await Task.yield()
            return try await service.save(roster, requestID: requestID)
        }
        task.cancel()

        let result = try await task.value

        #expect(result == .cancelledBeforeCommit(requestID: requestID, folderURL: folderURL))
        #expect(probe.directoryCreationCount == 0)
        #expect(probe.writeCount == 0)
    }

    @Test("overlapping roster reads are serialized")
    func overlappingReadsSerialize() async throws {
        let folderURL = URL(fileURLWithPath: "/virtual/match")
        let encoded = try JSONEncoder().encode(MatchRoster(folderURL: folderURL))
        let probe = MatchRosterFileIOProbe(readData: encoded, readDelay: 0.03)
        let service = MatchRosterService(fileIO: probe.fileIO)

        async let first = service.load(for: folderURL, requestID: UUID())
        async let second = service.load(for: folderURL, requestID: UUID())
        _ = await (first, second)

        #expect(probe.maximumConcurrentReads == 1)
    }

    @Test("cancellation during a synchronous write preserves commit evidence")
    func cancellationAfterCommit() async throws {
        let folderURL = URL(fileURLWithPath: "/virtual/match")
        let roster = MatchRoster(folderURL: folderURL)
        let queue = DispatchSerialQueue(label: "test.match-roster.cancel-write")
        let probe = MatchRosterFileIOProbe(cancelDuringWrite: true, checkContext: contextCheck(queue))
        let service = MatchRosterService(fileIO: probe.fileIO, filesystemQueue: queue)
        let requestID = UUID()

        let result = try await Task {
            try await MatchRosterExecutorContext.$marker.withValue("match-roster") {
                try await service.save(roster, requestID: requestID)
            }
        }.value

        guard case .committed(let commit) = result else {
            Issue.record("Expected an immutable save commit")
            return
        }
        #expect(commit.requestID == requestID)
        #expect(commit.folderURL == folderURL)
        #expect(commit.byteCount > 0)
        #expect(commit.cancellationRequestedAfterCommit)
        #expect(probe.directoryCreationCount == 1)
        #expect(probe.writeCount == 1)
    }

    @Test("cancellation during a read preserves task context and suppresses the snapshot")
    @MainActor
    func cancellationDuringRead() async throws {
        let folderURL = URL(fileURLWithPath: "/virtual/match")
        let bytes = try JSONEncoder().encode(MatchRoster(folderURL: folderURL))
        let queue = DispatchSerialQueue(label: "test.match-roster.cancel-read")
        let check = contextCheck(queue)
        let service = MatchRosterService(fileIO: MatchRosterFileIO(
            fileExists: { _ in check(); return true },
            readData: { _ in
                check()
                withUnsafeCurrentTask { $0?.cancel() }
                return bytes
            },
            createDirectory: { _ in Issue.record("A read created a directory") },
            writeData: { _, _, _ in Issue.record("A read wrote bytes") }
        ), filesystemQueue: queue)
        let requestID = UUID()
        let result = await Task {
            await MatchRosterExecutorContext.$marker.withValue("match-roster") {
                await service.load(for: folderURL, requestID: requestID)
            }
        }.value
        guard case .cancelledAfterRead(let resultID, let resultFolder, let byteCount) = result else {
            Issue.record("Expected cancellation evidence without a roster snapshot")
            return
        }
        #expect(resultID == requestID)
        #expect(resultFolder == folderURL)
        #expect(byteCount == bytes.count)
    }

    @Test("pre-cancelled loads skip every filesystem access")
    func preCancelledLoad() async {
        let folderURL = URL(fileURLWithPath: "/virtual/match")
        let service = MatchRosterService(fileIO: MatchRosterFileIO(
            fileExists: { _ in Issue.record("Cancelled load probed a path"); return false },
            readData: { _ in Issue.record("Cancelled load read data"); return Data() },
            createDirectory: { _ in Issue.record("Cancelled load created a directory") },
            writeData: { _, _, _ in Issue.record("Cancelled load wrote data") }
        ))
        let requestID = UUID()
        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await service.load(for: folderURL, requestID: requestID)
        }.value
        guard case .cancelledBeforeRead(let resultID, let resultFolder) = result else {
            Issue.record("Expected cancellation before filesystem access")
            return
        }
        #expect(resultID == requestID)
        #expect(resultFolder == folderURL)
    }

    private func contextCheck(_ queue: DispatchSerialQueue) -> @Sendable () -> Void {
        {
            #expect(queue.isIsolatingCurrentContext() == true)
            #expect(!Thread.isMainThread)
            #expect(MatchRosterExecutorContext.marker == "match-roster")
        }
    }

    @Test("callers await roster IO and reject stale UI loads")
    func callerSourceContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let faceViewModel = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/ViewModels/FaceRecognitionViewModel.swift"
            ),
            encoding: .utf8
        )
        let metadataViewModel = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/ViewModels/MetadataViewModel.swift"
            ),
            encoding: .utf8
        )

        #expect(faceViewModel.contains("await matchRosterService.load(for: standardized, requestID: requestID)"))
        #expect(faceViewModel.contains("matchRosterLoadRequestID == requestID"))
        #expect(faceViewModel.contains("await matchRosterService.save(roster, requestID: UUID())"))
        let variableResolver = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Models/VariableMetadataBatch.swift"
            ),
            encoding: .utf8
        )
        #expect(variableResolver.contains("await MatchRosterService.shared.load("))
        #expect(variableResolver.contains("guard !Task.isCancelled, case .loaded(let rosterSnapshot) = roster"))
        #expect(!variableResolver.contains("MatchRosterService().load(for:"))
        #expect(!metadataViewModel.contains("MatchRosterService().load(for:"))
    }
}

private nonisolated enum MatchRosterExecutorContext {
    @TaskLocal static var marker: String?
}

private nonisolated final class MatchRosterFileIOProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let suppliedReadData: Data
    private let checkContext: @Sendable () -> Void
    private let cancelDuringWrite: Bool
    private let readDelay: TimeInterval
    private var observedMainThread = false
    private var createdDirectories = 0
    private var writes = 0
    private var activeReads = 0
    private var maximumActiveReads = 0

    init(
        readData: Data = Data(),
        cancelDuringWrite: Bool = false,
        readDelay: TimeInterval = 0,
        checkContext: @escaping @Sendable () -> Void = {}
    ) {
        self.suppliedReadData = readData
        self.cancelDuringWrite = cancelDuringWrite
        self.readDelay = readDelay
        self.checkContext = checkContext
    }

    var fileIO: MatchRosterFileIO {
        MatchRosterFileIO(
            fileExists: { [self] _ in
                checkContext()
                lock.withLock {
                    observedMainThread = observedMainThread || Thread.isMainThread
                }
                return !suppliedReadData.isEmpty
            },
            readData: { [self] _ in
                checkContext()
                lock.withLock {
                    activeReads += 1
                    maximumActiveReads = max(maximumActiveReads, activeReads)
                }
                if readDelay > 0 { Thread.sleep(forTimeInterval: readDelay) }
                lock.withLock { activeReads -= 1 }
                return suppliedReadData
            },
            createDirectory: { [self] _ in
                checkContext()
                lock.withLock {
                    createdDirectories += 1
                    observedMainThread = observedMainThread || Thread.isMainThread
                }
            },
            writeData: { [self] _, _, _ in
                checkContext()
                lock.withLock {
                    writes += 1
                    observedMainThread = observedMainThread || Thread.isMainThread
                }
                if cancelDuringWrite {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        )
    }

    var ranOnMainThread: Bool { lock.withLock { observedMainThread } }
    var directoryCreationCount: Int { lock.withLock { createdDirectories } }
    var writeCount: Int { lock.withLock { writes } }
    var maximumConcurrentReads: Int { lock.withLock { maximumActiveReads } }
}

@Suite("Inline Match Setup team creation")
struct InlineMatchTeamDraftTests {
    @Test("Draft requires non-empty name and parses pasted roster lines")
    func draftValidationAndParsing() {
        var draft = InlineMatchTeamDraft()
        #expect(!draft.canSave)

        draft.name = "   "
        #expect(!draft.canSave)

        draft.name = "  Rosenborg BK  "
        draft.sport = .football
        draft.primaryColor = TeamKitColor(r: 1.0, g: 1.0, b: 1.0)
        draft.rosterText = """
        9 Erling Haaland
        10, Martin Odegaard
        invalid header line
        7\tJoshua King
        """
        #expect(draft.canSave)

        let team = draft.makeTeam()
        #expect(team.name == "Rosenborg BK")
        #expect(team.sport == .football)
        #expect(team.roster.map(\.number) == [7, 9, 10])
        #expect(team.roster.map(\.playerName) == ["Joshua King", "Erling Haaland", "Martin Odegaard"])
    }

    @Test("Merging imported roster text updates matching numbers and keeps existing players")
    func mergeImportedText() {
        var draft = InlineMatchTeamDraft(
            name: "Away United",
            rosterText: "9 Old Name\n11 Existing Player"
        )
        draft.mergeImportedText("9 New Name\n4 Defender")

        let players = draft.parsedRoster
        #expect(players.map(\.number) == [4, 9, 11])
        #expect(players.map(\.playerName) == ["Defender", "New Name", "Existing Player"])
    }

    @Test("RosterTextImporter strips UTF-8 BOM on line 1 and zero-row import keeps existing draft text")
    func bomHandlingAndZeroRowImportPreservation() {
        let bomText = "\u{FEFF}9 Erling Haaland\n10 Martin Ødegaard"
        let parsed = RosterTextImporter.merge(bomText, into: [])
        #expect(parsed.map(\.number) == [9, 10])
        #expect(parsed.map(\.playerName) == ["Erling Haaland", "Martin Ødegaard"])

        var draft = InlineMatchTeamDraft(
            name: "Home FC",
            rosterText: "in-progress unparsed notes\n9 Erling Haaland"
        )
        let merged = draft.mergeImportedText("Header only\nNo numbers here")
        #expect(!merged)
        #expect(draft.rosterText == "in-progress unparsed notes\n9 Erling Haaland")
    }
}

@Suite("Sports review queue photo grouping")
@MainActor
struct SportsReviewQueueGroupingTests {
    @Test("Multiple detections from the same image stay grouped together and consecutive in the queue")
    func groupsMultipleDetectionsPerImage() {
        let folder = URL(fileURLWithPath: "/synthetic-sports-review")
        let photoA = folder.appendingPathComponent("IMG_001.JPG")
        let photoB = folder.appendingPathComponent("IMG_002.JPG")
        let photoC = folder.appendingPathComponent("IMG_003.JPG")

        let faceOnA = UUID()
        let faceOnB = UUID()

        let detA1 = NumberDetection(
            imageURL: photoA,
            number: 12,
            numberConfidence: 0.9,
            boundingBox: CGRect(x: 0.6, y: 0.2, width: 0.1, height: 0.1),
            associatedFaceID: faceOnA,
            resolvedPlayerName: "Player Twelve",
            claimState: .suggested
        )

        let detA2 = NumberDetection(
            imageURL: photoA,
            number: 7,
            numberConfidence: 0.9,
            boundingBox: CGRect(x: 0.2, y: 0.2, width: 0.1, height: 0.1),
            associatedFaceID: nil,
            resolvedPlayerName: "Player Seven",
            claimState: .suggested
        )

        let detB = NumberDetection(
            imageURL: photoB,
            number: 5,
            numberConfidence: 0.9,
            boundingBox: CGRect(x: 0.3, y: 0.2, width: 0.1, height: 0.1),
            associatedFaceID: faceOnB,
            resolvedPlayerName: "Player Five",
            claimState: .suggested
        )

        let detC = NumberDetection(
            imageURL: photoC,
            number: 9,
            numberConfidence: 0.9,
            boundingBox: CGRect(x: 0.4, y: 0.2, width: 0.1, height: 0.1),
            associatedFaceID: nil,
            resolvedPlayerName: "Player Nine",
            claimState: .suggested
        )

        let model = FaceRecognitionViewModel(
            readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine()
        )
        let data = FolderFaceData(
            folderURL: folder,
            faces: [],
            groups: [],
            lastScanDate: Date(),
            scanComplete: true,
            numberDetections: [detB, detA1, detC, detA2]
        )
        model.faceData = data

        let groups = model.sportsReviewPhotoGroups
        // Photos with a .numberOnly claim (IMG_001 and IMG_003) surface ahead of IMG_002 (.unconfirmedFace only),
        // ordered by filename; both detections from IMG_001 stay together in one group.
        #expect(groups.map(\.imageURL) == [photoA, photoC, photoB])
        #expect(groups[0].items.map(\.detection.number) == [7, 12])
        #expect(groups[0].items.map(\.reason) == [.numberOnly, .unconfirmedFace])
        #expect(groups[1].items.map(\.detection.number) == [9])
        #expect(groups[2].items.map(\.detection.number) == [5])

        // Flat queue used by keyboard navigation matches grouped order so IMG_001's detections stay consecutive.
        #expect(model.sportsReviewItems.map(\.detection.number) == [7, 12, 9, 5])

        // Deciding one claim must not reorder the rest: #12 stays next, ahead of IMG_003.
        model.confirmNumberClaim(detA2.id)
        #expect(model.sportsReviewItems.map(\.detection.number) == [12, 9, 5])
        model.rejectNumberClaim(detA1.id)
        #expect(model.sportsReviewItems.map(\.detection.number) == [9, 5])
    }

    @Test("Review decisions undo one by one, a dismissed card in one step, and never after another edit")
    func undoesReviewDecisions() throws {
        let folder = URL(fileURLWithPath: "/synthetic-review-undo")
        let photo = folder.appendingPathComponent("IMG_001.JPG")
        func detection(_ number: Int, name: String?) -> NumberDetection {
            NumberDetection(imageURL: photo, number: number, numberConfidence: 0.5,
                            boundingBox: CGRect(x: Double(number) / 100, y: 0.2, width: 0.1, height: 0.1),
                            resolvedPlayerName: name, claimState: .suggested)
        }
        func team(_ name: String, _ player: String) -> Team {
            Team(name: name, primaryColor: TeamKitColor(r: 1, g: 0, b: 0), sport: .handball,
                 roster: [RosterPlayer(number: 7, playerName: player)])
        }
        let seven = detection(7, name: nil), nine = detection(9, name: "Nine")
        let strays = [detection(80, name: nil), detection(81, name: nil)]
        let model = FaceRecognitionViewModel(readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine())
        model.faceData = FolderFaceData(folderURL: folder, faces: [], groups: [], lastScanDate: Date(),
                                        scanComplete: true, numberDetections: [seven, nine] + strays)
        model.matchRoster = MatchRoster(folderURL: folder, homeTeamSnapshot: team("Home", "Home Seven"),
                                        awayTeamSnapshot: team("Away", "Away Seven"), mode: .team)
        model.ambiguousNumberDetections = [seven]
        func current(_ id: UUID) throws -> NumberDetection {
            try #require(model.faceData?.numberDetections?.first { $0.id == id })
        }
        #expect(model.lastReviewStep == nil)
        #expect(model.undoLastReviewStep() == nil)

        model.assignSide(.home, toNumberDetection: seven.id)
        model.confirmNumberClaim(seven.id)
        model.correctNumber(nine.id, to: 7)
        model.recordingReviewStep(.rejected, strays.map(\.id)) {
            for stray in strays { model.rejectNumberClaim(stray.id) }
        }
        #expect(model.lastReviewStep?.changes.count == 2)

        #expect(model.canUndoReviewStepWithKeyboard)
        #expect(model.undoLastReviewStep() == strays[0].id)
        #expect(try strays.allSatisfy { try current($0.id).effectiveClaimState == .suggested })
        #expect(model.canUndoReviewStepWithKeyboard)
        #expect(model.undoLastReviewStep() == nine.id)
        #expect(try current(nine.id).number == 9)
        #expect(try current(nine.id).resolvedPlayerName == "Nine")
        #expect(try current(nine.id).isUncertainReading)
        #expect(!model.ambiguousNumberDetections.contains { $0.id == nine.id })
        #expect(model.undoLastReviewStep() == seven.id)
        #expect(try current(seven.id).effectiveClaimState == .suggested)
        #expect(try current(seven.id).resolvedPlayerName == "Home Seven")
        #expect(model.undoLastReviewStep() == seven.id)
        #expect(try current(seven.id).manualTeamSide == nil)
        #expect(model.sportsReviewItems.first { $0.id == seven.id }?.reason == .ambiguousSide)
        #expect(model.lastReviewStep == nil)

        // Another kind of edit in between: the button still works, the shortcut does not.
        model.confirmNumberClaim(nine.id)
        model.detachNumberFromFace(strays[0].id)
        #expect(model.lastReviewStep != nil)
        #expect(!model.canUndoReviewStepWithKeyboard)
        // A decision overtaken by a rescan is not offered at all.
        model.faceData?.numberDetections?.removeAll { $0.id == nine.id }
        #expect(model.lastReviewStep == nil)
    }

    @Test("A number is corrected even when the folder has no match setup")
    func correctionWithoutMatchRoster() throws {
        let folder = URL(fileURLWithPath: "/synthetic-no-roster")
        let misread = NumberDetection(imageURL: folder.appendingPathComponent("A.JPG"), number: 8, numberConfidence: 1,
                                      boundingBox: CGRect(x: 0.4, y: 0.2, width: 0.1, height: 0.1),
                                      associatedFaceID: nil, resolvedPlayerName: "Old Eight", claimState: .suggested)
        let model = FaceRecognitionViewModel(readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine())
        model.faceData = FolderFaceData(folderURL: folder, faces: [], groups: [], lastScanDate: Date(),
                                        scanComplete: true, numberDetections: [misread])
        #expect(model.matchRoster == nil)
        #expect(model.sportsReviewItems.map(\.id) == [misread.id])

        model.correctNumber(misread.id, to: 28)

        let corrected = try #require(model.faceData?.numberDetections?.first { $0.id == misread.id })
        #expect(corrected.number == 28)
        #expect(corrected.resolvedPlayerName == nil)
        #expect(model.lastReviewStep?.action == .corrected)
        #expect(model.undoLastReviewStep() == misread.id)
        #expect(model.faceData?.numberDetections?.first?.number == 8)
        #expect(model.faceData?.numberDetections?.first?.resolvedPlayerName == "Old Eight")
    }

    @Test("Numbers nobody wears are reviewed last, and a corrected one joins the matched numbers")
    func unlistedNumbersComeLast() {
        let folder = URL(fileURLWithPath: "/synthetic-unlisted")
        func detection(_ file: String, _ number: Int, name: String? = nil, face: UUID? = nil,
                       _ state: NumberClaimState = .suggested) -> NumberDetection {
            NumberDetection(imageURL: folder.appendingPathComponent(file), number: number, numberConfidence: 1,
                            boundingBox: CGRect(x: 0.4, y: 0.2, width: 0.1, height: 0.1),
                            associatedFaceID: face, resolvedPlayerName: name, claimState: state)
        }
        func face(_ group: UUID) -> DetectedFace {
            DetectedFace(id: UUID(), imageURL: folder.appendingPathComponent("A.JPG"), faceRect: .zero,
                         featurePrintData: Data(), groupID: group, detectedAt: Date())
        }
        let namedID = UUID(), unnamedID = UUID()
        let namedFace = face(namedID), unnamedFace = face(unnamedID)
        let misread = detection("A.JPG", 1), matched = detection("B.JPG", 7, name: "Home Seven")
        let logos = [detection("B.JPG", 0), detection("C.JPG", 0)]
        let onUnnamed = detection("D.JPG", 55, face: unnamedFace.id)
        let model = FaceRecognitionViewModel(readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine())
        model.faceData = FolderFaceData(
            folderURL: folder, faces: [namedFace, unnamedFace],
            groups: [FaceGroup(id: namedID, name: "Known", representativeFaceID: namedFace.id, faceIDs: [namedFace.id]),
                     FaceGroup(id: unnamedID, name: nil, representativeFaceID: unnamedFace.id, faceIDs: [unnamedFace.id])],
            lastScanDate: Date(), scanComplete: true,
            numberDetections: [misread, matched, onUnnamed, detection("D.JPG", 56, face: namedFace.id),
                               detection("D.JPG", 57, .rejected)] + logos)
        #expect(model.sportsReviewItems.map(\.id) == [matched.id], "without teams no number could match")

        model.matchRoster = MatchRoster(
            folderURL: folder,
            homeTeamSnapshot: Team(name: "Home", primaryColor: TeamKitColor(r: 1, g: 0, b: 0), sport: .handball,
                                   roster: [RosterPlayer(number: 7, playerName: "Home Seven"),
                                            RosterPlayer(number: 11, playerName: "Home Eleven")]),
            awayTeamSnapshot: nil, mode: .team)
        #expect(model.sportsReviewItems.map(\.id) == [matched.id, misread.id, logos[0].id, logos[1].id, onUnnamed.id])
        #expect(model.sportsReviewItems.dropFirst().allSatisfy { $0.reason == .notOnTeamSheet && !$0.canConfirm })
        #expect(Set(model.sportsReviewPhotoGroups.map(\.id)).count == model.sportsReviewPhotoGroups.count)
        #expect(model.unlistedNumberCounts == [1: 1, 0: 2, 55: 1])

        model.rejectUnlistedNumbers(0)
        #expect(model.sportsReviewItems.map(\.id) == [matched.id, misread.id, onUnnamed.id])
        #expect(model.lastReviewStep?.changes.count == 2)
        #expect(model.undoLastReviewStep() == logos[0].id)
        #expect(model.unlistedNumberCounts[0] == 2)

        model.correctNumber(misread.id, to: 11)
        let corrected = model.sportsReviewItems.first { $0.id == misread.id }
        #expect(corrected?.detection.resolvedPlayerName == "Home Eleven")
        #expect(corrected?.canConfirm == true)
        #expect(model.sportsReviewItems.prefix(2).map(\.id) == [misread.id, matched.id])
    }

    @Test("rosterMatches resolves 0, 1, or 2 players by jersey number and quick-assigns face groups")
    func rosterMatchesAndQuickAssign() {
        let folder = URL(fileURLWithPath: "/synthetic-quick-assign")
        let homeTeam = Team(
            name: "Norway",
            primaryColor: TeamKitColor(r: 0.8, g: 0.1, b: 0.1),
            sport: .handball,
            roster: [
                RosterPlayer(number: 29, playerName: "Kristine Breistøl"),
                RosterPlayer(number: 9, playerName: "Nora Mørk"),
            ]
        )
        let awayTeam = Team(
            name: "France",
            primaryColor: TeamKitColor(r: 0.1, g: 0.1, b: 0.8),
            sport: .handball,
            roster: [
                RosterPlayer(number: 9, playerName: "Laura Flippes"),
                RosterPlayer(number: 15, playerName: "Estelle Nze Minko"),
            ]
        )

        let groupID = UUID()
        let faceID = UUID()
        let face = DetectedFace(
            id: faceID,
            imageURL: folder.appendingPathComponent("IMG_001.JPG"),
            faceRect: CGRect(x: 0.2, y: 0.2, width: 0.2, height: 0.2),
            featurePrintData: Data(),
            groupID: groupID,
            detectedAt: Date(),
            jerseyNumber: 29
        )
        let group = FaceGroup(id: groupID, name: nil, representativeFaceID: faceID, faceIDs: [faceID])

        let model = FaceRecognitionViewModel(
            readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine()
        )
        model.faceData = FolderFaceData(
            folderURL: folder,
            faces: [face],
            groups: [group],
            lastScanDate: Date(),
            scanComplete: true,
            activeLens: .sports
        )
        model.matchRoster = MatchRoster(
            folderURL: folder,
            homeTeamID: homeTeam.id,
            awayTeamID: awayTeam.id,
            homeTeamSnapshot: homeTeam,
            awayTeamSnapshot: awayTeam,
            mode: .team
        )

        // Single home match (#29)
        let singleHome = model.rosterMatches(forNumber: 29)
        #expect(singleHome.count == 1)
        #expect(singleHome[0].side == .home)
        #expect(singleHome[0].teamName == "Norway")
        #expect(singleHome[0].playerName == "Kristine Breistøl")

        // Single away match (#15)
        let singleAway = model.rosterMatches(forNumber: 15)
        #expect(singleAway.count == 1)
        #expect(singleAway[0].side == .away)
        #expect(singleAway[0].teamName == "France")
        #expect(singleAway[0].playerName == "Estelle Nze Minko")

        // Shared number on both teams (#9)
        let bothTeams = model.rosterMatches(forNumber: 9)
        #expect(bothTeams.count == 2)
        #expect(bothTeams.map(\.side) == [.home, .away])
        #expect(bothTeams.map(\.playerName) == ["Nora Mørk", "Laura Flippes"])

        // Missing number (#88)
        #expect(model.rosterMatches(forNumber: 88).isEmpty)

        // Quick-assigning #29 names the group without leaking the number into group.name
        let assigned = model.nameGroup(groupID, fromNumber: 29, side: singleHome[0].side)
        #expect(assigned)
        #expect(model.faceData?.groups.first(where: { $0.id == groupID })?.name == "Kristine Breistøl")

        // Event mode uses startlist only (even if a stale away snapshot exists)
        model.matchRoster = MatchRoster(
            folderURL: folder,
            homeTeamID: homeTeam.id,
            awayTeamID: awayTeam.id,
            homeTeamSnapshot: homeTeam,
            awayTeamSnapshot: awayTeam,
            mode: .event
        )
        let eventMatches = model.rosterMatches(forNumber: 9)
        #expect(eventMatches.count == 1)
        #expect(eventMatches[0].side == nil)
        #expect(eventMatches[0].playerName == "Nora Mørk")
        let eventAssigned = model.nameGroup(groupID, fromNumber: 9, side: eventMatches[0].side)
        #expect(eventAssigned)
        #expect(model.faceData?.groups.first(where: { $0.id == groupID })?.name == "Nora Mørk")
    }

    @Test("Switching team keeps the number, stays suggested, and survives re-resolution by colour")
    func switchTeamIsSticky() {
        let folder = URL(fileURLWithPath: "/synthetic-switch-team")
        let red = TeamKitColor(r: 0.9, g: 0.1, b: 0.1)
        let blue = TeamKitColor(r: 0.1, g: 0.1, b: 0.9)
        let home = Team(name: "Norway", primaryColor: red, roster: [
            RosterPlayer(number: 9, playerName: "Nora Mørk"),
            RosterPlayer(number: 29, playerName: "Kristine Breistøl"),
        ])
        let away = Team(name: "France", primaryColor: blue, roster: [
            RosterPlayer(number: 9, playerName: "Laura Flippes"),
        ])
        var shared = NumberDetection(
            imageURL: folder.appendingPathComponent("A.JPG"), number: 9, numberConfidence: 1,
            boundingBox: CGRect(x: 0.4, y: 0.4, width: 0.1, height: 0.1),
            jerseyColorRGB: red.colorRGB
        )
        shared.teamSide = .home
        shared.resolvedPlayerName = "Nora Mørk"
        var homeOnly = shared
        homeOnly = NumberDetection(imageURL: shared.imageURL, number: 29, numberConfidence: 1,
                                   boundingBox: shared.boundingBox, teamSide: .home)

        let model = FaceRecognitionViewModel(
            readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine()
        )
        var data = FolderFaceData(folderURL: folder, faces: [], groups: [], lastScanDate: Date(),
                                  scanComplete: true, activeLens: .sports)
        data.numberDetections = [shared, homeOnly]
        model.faceData = data
        let match = MatchRoster(folderURL: folder, homeTeamID: home.id, awayTeamID: away.id,
                                homeTeamSnapshot: home, awayTeamSnapshot: away, mode: .team)
        model.matchRoster = match

        #expect(model.otherTeamMatch(for: shared)?.playerName == "Laura Flippes")
        #expect(model.otherTeamMatch(for: homeOnly) == nil)
        #expect(!model.switchTeam(forNumberDetection: homeOnly.id))
        // The card shows the team either way, and which team has nobody to switch to.
        #expect(model.claimTeams(for: homeOnly)?.current.name == "Norway")
        #expect(model.claimTeams(for: homeOnly)?.other?.name == "France")

        #expect(model.switchTeam(forNumberDetection: shared.id))
        let switched = model.faceData?.numberDetections?.first { $0.id == shared.id }
        #expect(switched?.number == 9)
        #expect(switched?.resolvedPlayerName == "Laura Flippes")
        #expect(switched?.effectiveClaimState == .suggested)
        #expect(switched.flatMap { model.claimTeams(for: $0)?.current.name } == "France")

        // The sampled colour still says "home"; the hand-picked side must win.
        let resolved = FaceRecognitionViewModel.reconcileNumberClaims(
            faces: [], groups: [], existing: model.faceData?.numberDetections ?? [],
            resolver: PlayerResolver(), match: match,
            sideForColor: { _ in .home }, displayName: { $0.playerName }
        )
        #expect(resolved.numbers.first { $0.id == shared.id }?.resolvedPlayerName == "Laura Flippes")

        // Switching again returns to the original player.
        #expect(model.switchTeam(forNumberDetection: shared.id))
        #expect(model.faceData?.numberDetections?.first { $0.id == shared.id }?.resolvedPlayerName == "Nora Mørk")
    }

    @Test("Team staff round-trips, survives sharing, and follows players in the priority slots")
    func teamStaff() throws {
        let kit = TeamKitColor(r: 0.9, g: 0.1, b: 0.1)
        let home = Team(name: "Norway", primaryColor: kit, taggingKey: "no",
                        roster: [RosterPlayer(number: 9, playerName: "Nora Mørk")],
                        staff: [TeamStaffMember(name: "Test Trainer", role: "Head coach"),
                                TeamStaffMember(name: "  ")])
        // "ht" makes this team's player #1 "ht1", which must not be taken by the home coach.
        let away = Team(name: "France", primaryColor: kit, taggingKey: "ht",
                        roster: [RosterPlayer(number: 1, playerName: "Laura Glauser")])

        let decoded = try JSONDecoder().decode(Team.self, from: JSONEncoder().encode(home))
        #expect(decoded.effectiveStaff.map(\.name) == ["Test Trainer"])
        let shared = try TeamLibraryBundle.decodeTeams(from: TeamLibraryBundle.exportData(for: [home]))
        #expect(shared.first?.effectiveStaff.map(\.name) == ["Test Trainer"])

        // Files written before staff existed still decode.
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(home)) as? [String: Any])
        object.removeValue(forKey: "staff")
        let legacy = try JSONDecoder().decode(Team.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(legacy.effectiveStaff.isEmpty)
        let merged = TeamLibraryBundle.prepareImport([legacy], existing: [home], strategy: .updateExistingPreservingFaces)
        #expect(merged.first?.effectiveStaff.map(\.name) == ["Test Trainer"])

        let match = MatchRoster(folderURL: URL(fileURLWithPath: "/synthetic-staff"),
                                homeTeamSnapshot: home, awayTeamSnapshot: away, mode: .team)
        let slots = FolderPrioritizedPeopleMerger.slots(missionPeople: [], matchRoster: match)
        #expect(slots.map(\.person.name) == ["Nora Mørk", "Laura Glauser", "Test Trainer"])
        let coach = try #require(slots.last)
        #expect(coach.isStaff)
        #expect(coach.shortcutCodes == ["3", "not1"])
        #expect(coach.person.role == "Head coach Norway")
    }

    @Test("Match Setup only offers opponents from the same sport")
    func matchTeamFilter() {
        let kit = TeamKitColor(r: 1, g: 0, b: 0)
        let norway = Team(name: "Norway", primaryColor: kit, sport: .handball)
        let france = Team(name: "France", primaryColor: kit, sport: .handball)
        let brann = Team(name: "Brann", primaryColor: kit, sport: .football)
        let unset = Team(name: "Unset", primaryColor: kit)
        let all = [norway, france, brann, unset]

        #expect(MatchTeamFilter.options(from: all, opponent: nil, currentID: nil).count == 4)
        #expect(MatchTeamFilter.options(from: all, opponent: norway, currentID: nil).map(\.name) == ["France", "Unset"])
        // An older mismatched selection stays visible rather than leaving the picker blank.
        #expect(MatchTeamFilter.options(from: all, opponent: norway, currentID: brann.id).map(\.name)
            == ["France", "Brann", "Unset"])

        // Filtering by sport works before any team is chosen, and combines with the opponent.
        #expect(MatchTeamFilter.sports(in: all) == [.football, .handball, .other])
        #expect(MatchTeamFilter.options(from: all, sport: .handball, opponent: nil, currentID: nil).map(\.name)
            == ["Norway", "France"])
        #expect(MatchTeamFilter.options(from: all, sport: .handball, opponent: norway, currentID: nil).map(\.name)
            == ["France"])
    }

    @Test("Team search matches words in the name or sport, ignoring accents")
    func teamSearch() {
        let color = TeamKitColor(r: 1, g: 0, b: 0)
        let teams = [
            Team(name: "Bodø/Glimt", primaryColor: color, sport: .football),
            Team(name: "Håndball Norge", primaryColor: color, sport: .handball),
            Team(name: "Norge", primaryColor: color, sport: .football),
            Team(name: "Norge", primaryColor: color, sport: .handball),
        ]
        #expect(MatchTeamFilter.search(teams, query: "  ") == teams)
        #expect(MatchTeamFilter.search(teams, query: "norge") == [teams[2], teams[3], teams[1]])
        #expect(MatchTeamFilter.search(teams, query: "norge handball") == [teams[1], teams[3]])
        #expect(MatchTeamFilter.search(teams, query: "GLIMT foot") == [teams[0]])
        #expect(MatchTeamFilter.search(teams, query: "sverige").isEmpty)
    }

    @Test("Confirmed numbers join the player's face group once per photo, only where no face is shown")
    func confirmedNumbersJoinFaceGroup() {
        let folder = URL(fileURLWithPath: "/synthetic-number-groups")
        func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
        func number(_ file: String, _ name: String, _ state: NumberClaimState, confidence: Float = 0.9) -> NumberDetection {
            NumberDetection(imageURL: url(file), number: 9, numberConfidence: confidence,
                            boundingBox: CGRect(x: 0.4, y: 0.4, width: 0.1, height: 0.1),
                            resolvedPlayerName: name, claimState: state)
        }
        let groupID = UUID(), otherID = UUID()
        let face = DetectedFace(id: UUID(), imageURL: url("A.JPG"), faceRect: .zero, featurePrintData: Data(),
                                groupID: groupID, detectedAt: Date())
        let otherFace = DetectedFace(id: UUID(), imageURL: url("B.JPG"), faceRect: .zero, featurePrintData: Data(),
                                     groupID: otherID, detectedAt: Date())
        let group = FaceGroup(id: groupID, name: "Nora Mørk", representativeFaceID: face.id, faceIDs: [face.id])
        let other = FaceGroup(id: otherID, name: "Kristin Venn", representativeFaceID: otherFace.id, faceIDs: [otherFace.id])

        let best = number("B.JPG", "nora mørk", .confirmed, confidence: 0.95)
        let detections = [
            number("A.JPG", "Nora Mørk", .confirmed),       // face already shown for this photo
            number("B.JPG", "Nora Mørk", .confirmed, confidence: 0.5), // weaker duplicate
            best,                                            // another player's face doesn't cover it
            number("C.JPG", "Nora Mørk", .suggested),
            number("D.JPG", "Nora Mørk", .rejected),
            number("E.JPG", "No Face Group", .confirmed),
        ]

        let result = FaceRecognitionViewModel.confirmedNumbersByGroup(
            groups: [group, other], visibleFaces: [face, otherFace], detections: detections
        )
        #expect(result[groupID]?.map(\.id) == [best.id])
        #expect(result[otherID] == nil)

        // With the face hidden by the sharpness filter, the number stands in for it.
        let hidden = FaceRecognitionViewModel.confirmedNumbersByGroup(
            groups: [group, other], visibleFaces: [otherFace], detections: detections
        )
        #expect(hidden[groupID]?.map(\.imageURL.lastPathComponent) == ["A.JPG", "B.JPG"])
    }

    @Test("Full screen steps through a group's faces and jersey numbers, once per photo")
    func fullScreenStepsThroughFacesAndNumbers() {
        let folder = URL(fileURLWithPath: "/synthetic-number-navigation")
        func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
        func number(_ file: String, _ name: String, _ state: NumberClaimState = .confirmed) -> NumberDetection {
            NumberDetection(imageURL: url(file), number: 9, numberConfidence: 1,
                            boundingBox: CGRect(x: 0.4, y: 0.4, width: 0.1, height: 0.1),
                            resolvedPlayerName: name, claimState: state)
        }
        let groupID = UUID()
        let faces = ["A.JPG", "A.JPG", "B.JPG"].map {
            DetectedFace(id: UUID(), imageURL: url($0), faceRect: .zero, featurePrintData: Data(),
                         groupID: groupID, detectedAt: Date())
        }
        let group = FaceGroup(id: groupID, name: "Nora Mørk", representativeFaceID: faces[0].id, faceIDs: faces.map(\.id))
        let c = number("C.JPG", "Nora Mørk"), d = number("D.JPG", "Nora Mørk")
        let pending = number("E.JPG", "Nora Mørk", .suggested)
        let model = FaceRecognitionViewModel(readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine())
        model.faceData = FolderFaceData(folderURL: folder, faces: faces, groups: [group], lastScanDate: Date(),
                                        scanComplete: true, numberDetections: [c, d, pending], activeLens: .sports)

        let fromNumber = model.fullScreenNavigationItems(opening: d.id, in: d.imageURL)
        #expect(fromNumber?.map(\.faceID) == [faces[0].id, faces[2].id, c.id, d.id])
        #expect(fromNumber?.map(\.imageURL.lastPathComponent) == ["A.JPG", "B.JPG", "C.JPG", "D.JPG"])
        // The opened face represents its photo, and numbers follow the faces.
        #expect(model.fullScreenNavigationItems(opening: faces[1].id, in: url("A.JPG"))?.map(\.faceID)
            == [faces[1].id, faces[2].id, c.id, d.id])
        #expect(model.fullScreenNavigationItems(opening: pending.id, in: pending.imageURL) == nil)
    }

    // MARK: Reviewing without a match

    @Test func continuingWithoutAMatchReviewsTheNumbersAndNamesThemForTheFolder() async throws {
        let folder = URL(fileURLWithPath: "/synthetic-no-match")
        let groupID = UUID()
        let face = DetectedFace(id: UUID(), imageURL: folder.appendingPathComponent("A.JPG"), faceRect: .zero,
                                featurePrintData: Data(), groupID: groupID, detectedAt: Date())
        func detection(_ file: String, _ number: Int, face: UUID? = nil) -> NumberDetection {
            NumberDetection(imageURL: folder.appendingPathComponent(file), number: number, numberConfidence: 1,
                            boundingBox: CGRect(x: 0.4, y: 0.2, width: 0.1, height: 0.1), associatedFaceID: face)
        }
        let onFace = detection("A.JPG", 7, face: face.id), back = detection("B.JPG", 7), other = detection("C.JPG", 10)
        let model = FaceRecognitionViewModel(readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine())
        model.faceData = FolderFaceData(
            folderURL: folder, faces: [face],
            groups: [FaceGroup(id: groupID, name: nil, representativeFaceID: face.id, faceIDs: [face.id])],
            lastScanDate: Date(), scanComplete: true, numberDetections: [onFace, back, other], activeLens: .sports)
        #expect(model.jerseyQueueNeedsMatch)
        #expect(model.sportsReviewItems.isEmpty)

        model.matchRoster = MatchRoster(folderURL: folder)
        model.matchRoster?.reviewsWithoutTeams = true
        model.runSportsResolution()
        #expect(!model.jerseyQueueNeedsMatch)
        #expect(model.isReviewingJerseysWithoutMatch)
        #expect(Set(model.sportsReviewItems.map(\.id)) == [onFace.id, back.id, other.id])
        #expect(model.sportsReviewItems.allSatisfy { $0.reason == .notOnTeamSheet })

        // Naming who wears #7 suggests the name for every #7 in the folder, still to confirm.
        #expect(await model.addFolderPlayer(name: "Kari Nordmann", number: 7))
        #expect(model.folderPlayers.map(\.playerName) == ["Kari Nordmann"])
        let named = model.sportsReviewItems.filter { $0.detection.number == 7 }
        #expect(named.count == 2)
        #expect(named.allSatisfy { $0.detection.resolvedPlayerName == "Kari Nordmann" && $0.canConfirm })
        #expect(model.sportsReviewItems.first { $0.id == other.id }?.reason == .notOnTeamSheet)
        #expect(model.jerseyGroupPlan(for: try #require(named.first { $0.id == onFace.id }).detection)
            == .newGroup(faceID: face.id, name: "Kari Nordmann"), "a lone face is named where it is")

        // One name per number: a second #7 needs the match to tell the teams apart.
        #expect(await model.addFolderPlayer(name: "Ola Nordmann", number: 7) == false)
        #expect(model.folderPlayers.count == 1)

        model.confirmNumberClaim(onFace.id)
        #expect(model.group(byID: groupID)?.name == "Kari Nordmann")

        // Choosing a team takes over from the folder's own names.
        model.matchRoster?.homeTeamSnapshot = Team(name: "Home", primaryColor: TeamKitColor(r: 1, g: 0, b: 0),
                                                   sport: .handball,
                                                   roster: [RosterPlayer(number: 10, playerName: "Home Ten")])
        #expect(model.matchRoster?.resolutionRoster?.homeTeamSnapshot?.name == "Home")
        #expect(!model.isReviewingJerseysWithoutMatch)
        model.runSportsResolution()
        #expect(model.sportsReviewItems.first { $0.id == other.id }?.detection.resolvedPlayerName == "Home Ten")
        #expect(model.sportsReviewItems.first { $0.id == back.id }?.reason == .notOnTeamSheet)
    }

    @Test func theFolderNamesRoundTripAndOldRostersStillDecode() throws {
        var roster = MatchRoster(folderURL: URL(fileURLWithPath: "/tmp/match"))
        roster.reviewsWithoutTeams = true
        roster.folderPlayers = [RosterPlayer(number: 9, playerName: "Nora")]
        let decoded = try JSONDecoder().decode(MatchRoster.self, from: JSONEncoder().encode(roster))
        #expect(decoded.isReviewingWithoutTeams)
        #expect(decoded.folderPlayers?.map(\.playerName) == ["Nora"])
        #expect(decoded.resolutionRoster?.effectiveMode == .event)
        #expect(decoded.resolutionRoster?.eventStartlist?.player(forNumber: 9)?.playerName == "Nora")
        // The folder's names never show as a team (no `{team1}` / `{match}` value).
        #expect(SportsMatchVariables(roster: decoded).match.isEmpty)

        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(MatchRoster(folderURL: URL(fileURLWithPath: "/tmp/match")))) as! [String: Any]
        legacy.removeValue(forKey: "reviewsWithoutTeams")
        legacy.removeValue(forKey: "folderPlayers")
        let old = try JSONDecoder().decode(MatchRoster.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(!old.isReviewingWithoutTeams)
        #expect(old.resolutionRoster == nil)
    }
}

@Suite struct TeamSheetTests {
    @Test func listsBothTeamsAndFindsByNumberOrName() {
        var home = Team(name: "Norge", primaryColor: .init(r: 1, g: 0, b: 0))
        home.roster = [RosterPlayer(number: 33, playerName: "Kari Ås"), RosterPlayer(number: 7, playerName: "Stine Skogrand")]
        home.staff = [TeamStaffMember(name: "Ole Trener", role: "Head coach")]
        var away = Team(name: "Spania", primaryColor: .init(r: 0, g: 0, b: 1))
        away.roster = [RosterPlayer(number: 7, playerName: "Ana Ruiz")]
        let sheet = TeamSheet(match: MatchRoster(
            folderURL: URL(fileURLWithPath: "/tmp/match"), homeTeamSnapshot: home, awayTeamSnapshot: away))

        #expect(sheet.columns.map(\.teamName) == ["Norge", "Spania"])
        #expect(sheet.columns.first?.entries.map(\.name) == ["Stine Skogrand", "Kari Ås", "Ole Trener"])
        #expect(sheet.matches("7").map(\.name) == ["Stine Skogrand", "Ana Ruiz"])
        #expect(sheet.matches("3").isEmpty)
        #expect(sheet.matches("#33").map(\.name) == ["Kari Ås"])
        #expect(sheet.matches("as").map(\.name) == ["Kari Ås"])
        #expect(sheet.matches("coach").map(\.name) == ["Ole Trener"])
        #expect(sheet.matches(" ").isEmpty)
    }
}

@MainActor
@Suite struct FaceSelectionNumberTests {
    @Test("Keyboard focus returns to whichever of the faces and the review queue had it last")
    func keyboardFocusReturns() {
        let state = FaceSelectionState()
        state.keyboardAreaDidChange(.faces, isActive: true)
        state.requestKeyboardFocus()
        #expect(state.focusRequestToken == 1)
        #expect(state.queueFocusRequestToken == 0)

        // SwiftUI may report the queue's gain before or after the grid's loss.
        state.keyboardAreaDidChange(.queue, isActive: true)
        state.keyboardAreaDidChange(.faces, isActive: false)
        #expect(state.keyboardArea == .queue)

        // A full-screen viewer takes the keyboard, then closes.
        state.keyboardAreaDidChange(.queue, isActive: false)
        #expect(state.keyboardArea == nil)
        state.requestKeyboardFocus()
        #expect(state.focusRequestToken == 1)
        #expect(state.queueFocusRequestToken == 1)

        state.queueDidClose()
        state.requestKeyboardFocus()
        #expect(state.focusRequestToken == 2)
        #expect(state.queueFocusRequestToken == 1)
    }

    @Test func numberAndFaceSelectionsAreExclusive() {
        let state = FaceSelectionState()
        let face = UUID(), number = UUID()
        state.selectFace(face)
        state.selectNumber(number)
        #expect(state.selectedNumberID == number)
        #expect(state.selectedFaceIDs.isEmpty)
        #expect(state.previewTargetFaceID == nil)
        state.toggleSelection(face, commandKey: true)
        #expect(state.selectedNumberID == nil)
        #expect(state.selectedFaceIDs == [face])
    }
}

@Suite struct TeamKitColorTests {
    @Test func conversionDriftIsNotAColorChange() {
        let saved = TeamKitColor(r: 0.2, g: 0.4, b: 0.9)
        #expect(saved.isSameColor(as: TeamKitColor(r: 0.19999994, g: 0.39999995, b: 0.89999998)))
        #expect(!saved.isSameColor(as: TeamKitColor(r: 0.21, g: 0.4, b: 0.9)))
    }
}

@Suite("Confirming a jersey number places its face in the groups")
@MainActor
struct JerseyConfirmGroupingTests {
    private let folder = URL(fileURLWithPath: "/synthetic-jersey-groups")

    private func face(_ photo: String, groupID: UUID) -> DetectedFace {
        DetectedFace(id: UUID(), imageURL: folder.appendingPathComponent("\(photo).jpg"), faceRect: .zero,
                     featurePrintData: Data(), groupID: groupID, detectedAt: .now, qualityScore: 0.9, captureQuality: 0.9)
    }

    private func claim(on face: DetectedFace?, photo: String, name: String = "Nora Mørk") -> NumberDetection {
        NumberDetection(imageURL: face?.imageURL ?? folder.appendingPathComponent("\(photo).jpg"), number: 7,
                        numberConfidence: 0.9, boundingBox: CGRect(x: 0.4, y: 0.5, width: 0.1, height: 0.1),
                        associatedFaceID: face?.id, resolvedPlayerName: name, claimState: .suggested)
    }

    private func model(groups: [FaceGroup], faces: [DetectedFace], claims: [NumberDetection]) -> FaceRecognitionViewModel {
        let model = FaceRecognitionViewModel(readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine())
        model.faceData = FolderFaceData(folderURL: folder, faces: faces, groups: groups, lastScanDate: Date(),
                                        scanComplete: true, numberDetections: claims)
        return model
    }

    @Test func theFacesUnnamedGroupIsNamedAfterThePlayer() throws {
        let groupID = UUID()
        let a = face("a", groupID: groupID), b = face("b", groupID: groupID)
        let group = FaceGroup(id: groupID, name: nil, representativeFaceID: a.id, faceIDs: [a.id, b.id])
        let number = claim(on: a, photo: "a")
        let model = model(groups: [group], faces: [a, b], claims: [number])
        #expect(model.jerseyGroupPlan(for: number) == .nameGroup(groupID: groupID, name: "Nora Mørk"))

        model.confirmNumberClaim(number.id)
        #expect(model.group(byID: groupID)?.name == "Nora Mørk")
        #expect(model.faceData?.numberDetections?.first?.effectiveClaimState == .confirmed)

        // One step puts both back.
        #expect(model.undoLastReviewStep() == number.id)
        #expect(model.group(byID: groupID)?.name == nil)
        #expect(model.faceData?.numberDetections?.first?.effectiveClaimState == .suggested)

        // Once something else is edited, putting the groups back would undo that too.
        model.confirmNumberClaim(number.id)
        model.nameGroup(groupID, name: "Someone Else")
        #expect(model.lastReviewStep == nil)
    }

    @Test func undoNeverRestoresGroupsOverFacesALiveScanAddedSince() throws {
        let groupID = UUID()
        let a = face("a", groupID: groupID)
        let group = FaceGroup(id: groupID, name: nil, representativeFaceID: a.id, faceIDs: [a.id])
        let number = claim(on: a, photo: "a")
        let model = model(groups: [group], faces: [a], claims: [number])

        model.confirmNumberClaim(number.id)
        #expect(model.lastReviewStep != nil)

        // A live-scan batch lands without counting as a user edit.
        let lateGroupID = UUID()
        let late = face("late", groupID: lateGroupID)
        model.faceData?.faces.append(late)
        model.faceData?.groups.append(FaceGroup(id: lateGroupID, name: nil, representativeFaceID: late.id,
                                                faceIDs: [late.id]))

        // Restoring the pre-step groups would silently drop the new face.
        #expect(model.lastReviewStep == nil)
        #expect(model.undoLastReviewStep() == nil)
        #expect(model.face(byID: late.id) != nil)
    }

    @Test func aNumberDroppedOnAPersonIsOneUndoableStep() throws {
        let groupID = UUID(), otherID = UUID()
        let a = face("a", groupID: groupID), x = face("b", groupID: otherID)
        let groups = [
            FaceGroup(id: groupID, name: nil, representativeFaceID: a.id, faceIDs: [a.id]),
            FaceGroup(id: otherID, name: nil, representativeFaceID: x.id, faceIDs: [x.id]),
        ]
        let number = claim(on: x, photo: "b")
        let model = model(groups: groups, faces: [a, x], claims: [number])

        // Dragged onto the unnamed group: the number binds to it and names it.
        model.bindNumberDetection(number.id, toGroup: groupID)
        #expect(model.group(byID: groupID)?.name == "Nora Mørk")
        #expect(model.faceData?.numberDetections?.first?.associatedFaceID == a.id)
        #expect(model.faceData?.numberDetections?.first?.effectiveClaimState == .confirmed)

        #expect(model.undoLastReviewStep() == number.id)
        #expect(model.group(byID: groupID)?.name == nil)
        #expect(model.faceData?.numberDetections?.first?.associatedFaceID == x.id)
        #expect(model.faceData?.numberDetections?.first?.effectiveClaimState == .suggested)
    }

    @Test func theFaceJoinsThePlayersGroup() throws {
        let noraID = UUID(), otherID = UUID()
        let n = face("a", groupID: noraID), x = face("b", groupID: otherID), y = face("c", groupID: otherID)
        let groups = [
            FaceGroup(id: noraID, name: "Nora Mørk", representativeFaceID: n.id, faceIDs: [n.id]),
            FaceGroup(id: otherID, name: nil, representativeFaceID: x.id, faceIDs: [x.id, y.id]),
        ]
        let number = claim(on: x, photo: "b")
        let model = model(groups: groups, faces: [n, x, y], claims: [number])
        #expect(model.jerseyGroupPlan(for: number) == .moveFace(faceID: x.id, groupID: noraID))

        model.confirmNumberClaim(number.id)
        #expect(model.face(byID: x.id)?.groupID == noraID)
        #expect(model.group(byID: otherID)?.faceIDs == [y.id])
        // The rest of the unnamed group isn't renamed.
        #expect(model.group(byID: otherID)?.name == nil)

        model.undoLastReviewStep()
        #expect(model.face(byID: x.id)?.groupID == otherID)
        #expect(Set(model.group(byID: otherID)?.faceIDs ?? []) == [x.id, y.id])
    }

    @Test func anUnmatchedFaceOrSomeoneElsesFaceStartsANewGroup() throws {
        let loneID = UUID(), kariID = UUID()
        let lone = face("a", groupID: loneID)
        let k1 = face("b", groupID: kariID), k2 = face("c", groupID: kariID)
        let groups = [
            FaceGroup(id: loneID, name: nil, representativeFaceID: lone.id, faceIDs: [lone.id]),
            FaceGroup(id: kariID, name: "Kari", representativeFaceID: k1.id, faceIDs: [k1.id, k2.id]),
        ]
        let onLone = claim(on: lone, photo: "a"), onKari = claim(on: k2, photo: "c", name: "Ida")
        let model = model(groups: groups, faces: [lone, k1, k2], claims: [onLone, onKari])
        #expect(model.jerseyGroupPlan(for: onLone) == .newGroup(faceID: lone.id, name: "Nora Mørk"))
        #expect(model.jerseyGroupPlan(for: onKari) == .newGroup(faceID: k2.id, name: "Ida"))

        // The unmatched face's own group leaves Unmatched with the player's name.
        model.confirmNumberClaim(onLone.id)
        #expect(model.group(byID: loneID)?.name == "Nora Mørk")

        model.confirmNumberClaim(onKari.id)
        let ida = try #require(model.face(byID: k2.id)?.groupID.flatMap { model.group(byID: $0) })
        #expect(ida.name == "Ida")
        #expect(ida.faceIDs == [k2.id])
        #expect(model.group(byID: kariID)?.faceIDs == [k1.id])
    }

    @Test func aNumberWithoutAFaceOnlyAddsAPlayer() {
        let noraID = UUID()
        let n = face("a", groupID: noraID)
        let groups = [FaceGroup(id: noraID, name: "Nora Mørk", representativeFaceID: n.id, faceIDs: [n.id])]
        let known = claim(on: nil, photo: "b"), unknown = claim(on: nil, photo: "c", name: "Ida")
        let model = model(groups: groups, faces: [n], claims: [known, unknown])
        #expect(model.jerseyGroupPlan(for: known) == .existing(groupID: noraID))
        #expect(model.jerseyGroupPlan(for: unknown) == .newPlayer(name: "Ida"))

        model.confirmNumberClaim(unknown.id)
        #expect(model.faceData?.groups.map(\.id) == [noraID])
        #expect(model.faceData?.groups.first?.name == "Nora Mørk")
        #expect(model.confirmedPlayerCards.map(\.name) == ["Ida"])
    }
}

// MARK: - Team category, match row quick pick and match variables

@Suite struct TeamCategoryTests {
    @Test("Team files written before categories decode with no category")
    func legacyTeamDecodesWithoutCategory() throws {
        let legacy = """
        {"id":"\(UUID().uuidString)","name":"Norge (Kvinner)","primaryColor":{"r":0.8,"g":0.1,"b":0.1},
         "sport":"handball","roster":[{"id":"\(UUID().uuidString)","number":7,"playerName":"Ada"}],
         "createdAt":0,"updatedAt":0}
        """
        let team = try JSONDecoder().decode(Team.self, from: Data(legacy.utf8))
        #expect(team.category == nil)
        // Names are never migrated automatically.
        #expect(team.name == "Norge (Kvinner)")
        #expect(team.effectiveSport == .handball)
    }

    @Test("The category round-trips through JSON and the sharing bundle")
    func categoryRoundTrips() throws {
        for category in TeamCategory.allCases {
            let team = Team(name: "Norge", primaryColor: TeamKitColor(r: 1, g: 0, b: 0), sport: .handball, category: category)
            let decoded = try JSONDecoder().decode(Team.self, from: JSONEncoder().encode(team))
            #expect(decoded.category == category)
            #expect(TeamLibraryBundle.sanitizedForSharing(team).category == category)
            let bundle = try TeamLibraryBundle.exportData(for: [team])
            #expect(try TeamLibraryBundle.decodeTeams(from: bundle).first?.category == category)
        }
        let unset = Team(name: "Norge", primaryColor: TeamKitColor(r: 1, g: 0, b: 0))
        let json = String(decoding: try JSONEncoder().encode(unset), as: UTF8.self)
        #expect(!json.contains("category"))
    }

    @Test("Importing an older bundle keeps a local category, and women's and men's teams stay apart")
    func importKeepsCategory() {
        let local = Team(name: "Norge", primaryColor: TeamKitColor(r: 1, g: 0, b: 0), sport: .handball, category: .women)
        let incoming = Team(name: "Norge", primaryColor: TeamKitColor(r: 1, g: 0, b: 0), sport: .handball)
        let merged = TeamLibraryBundle.prepareImport(
            [incoming], existing: [local], strategy: .updateExistingPreservingFaces
        )
        #expect(merged.first?.id == local.id)
        #expect(merged.first?.category == .women)

        let men = Team(name: "Norge", primaryColor: TeamKitColor(r: 1, g: 0, b: 0), sport: .handball, category: .men)
        #expect(TeamLibraryBundle.matchingExistingTeam(for: men, in: [local]) == nil)
    }

    @Test("A trailing category in a team name is recognised, other names are left alone")
    func splitsTrailingCategory() {
        #expect(TeamCategory.splitTrailingCategory(from: "Norge (Kvinner)")?.name == "Norge")
        #expect(TeamCategory.splitTrailingCategory(from: "Norge (Kvinner)")?.category == .women)
        #expect(TeamCategory.splitTrailingCategory(from: "Montenegro (Women) ")?.category == .women)
        #expect(TeamCategory.splitTrailingCategory(from: "Brann Herrer")?.name == "Brann")
        #expect(TeamCategory.splitTrailingCategory(from: "Brann Herrer")?.category == .men)
        #expect(TeamCategory.splitTrailingCategory(from: "Norway Men")?.category == .men)
        #expect(TeamCategory.splitTrailingCategory(from: "Norway Women")?.category == .women)
        #expect(TeamCategory.splitTrailingCategory(from: "Manchester United") == nil)
        #expect(TeamCategory.splitTrailingCategory(from: "Yemen") == nil)
        #expect(TeamCategory.splitTrailingCategory(from: "(Women)") == nil)
    }

    @Test("Category words follow the language chosen in the template, falling back to English")
    func categoryMetadataWords() {
        #expect(TeamCategory.women.metadataWord(languageCode: nil) == "women")
        #expect(TeamCategory.women.metadataWord(languageCode: "nb") == "kvinner")
        #expect(TeamCategory.men.metadataWord(languageCode: "no") == "menn")
        #expect(TeamCategory.men.metadataWord(languageCode: "nb-NO") == "menn")
        #expect(TeamCategory.women.metadataWord(languageCode: "de") == "Frauen")
        #expect(TeamCategory.mixed.metadataWord(languageCode: "fr") == "mixte")
        #expect(TeamCategory.women.metadataWord(languageCode: "xx") == "women")
    }
}

@Suite struct MatchTeamQuickPickTests {
    private let folder = URL(fileURLWithPath: "/tmp/match")
    private func team(_ name: String, _ sport: TeamSport?, _ category: TeamCategory? = nil) -> Team {
        Team(name: name, primaryColor: TeamKitColor(r: 0.2, g: 0.4, b: 0.9), sport: sport, category: category)
    }

    @Test("Team 2 shows for team sports and legacy teams, not for individual events")
    func secondTeamFollowsSport() {
        for sport in [TeamSport.football, .handball, .basketball, .iceHockey, .volleyball, .rugby, .americanFootball, .other] {
            #expect(sport.isTeamSport)
            let roster = MatchRoster(folderURL: folder, homeTeamSnapshot: team("A", sport), mode: .team)
            #expect(MatchTeamQuickPick.showsSecondTeam(roster))
        }
        #expect(MatchTeamQuickPick.showsSecondTeam(MatchRoster(folderURL: folder, homeTeamSnapshot: team("A", nil))))
        for sport in [TeamSport.athletics, .cycling] {
            #expect(!sport.isTeamSport)
            let roster = MatchRoster(folderURL: folder, homeTeamSnapshot: team("Start list", sport), mode: .team)
            #expect(!MatchTeamQuickPick.showsSecondTeam(roster))
        }
        #expect(!MatchTeamQuickPick.showsSecondTeam(nil))
        #expect(!MatchTeamQuickPick.showsSecondTeam(MatchRoster(folderURL: folder)))
        #expect(!MatchTeamQuickPick.showsSecondTeam(
            MatchRoster(folderURL: folder, homeTeamSnapshot: team("Marathon", .athletics), mode: .event)))
        // An away team already set stays visible.
        #expect(MatchTeamQuickPick.showsSecondTeam(MatchRoster(folderURL: folder, awayTeamSnapshot: team("B", .football))))
    }

    @Test("Picks produce the same setup calls as Match Setup")
    func picksMapToSetupCalls() {
        let norway = team("Norge", .handball, .women)
        let montenegro = team("Montenegro", .handball, .women)
        let brann = team("Brann", .football)
        let marathon = team("Oslo Marathon", .athletics)
        let roster = MatchRoster(folderURL: folder, homeTeamID: norway.id, awayTeamID: montenegro.id,
                                 homeTeamSnapshot: norway, awayTeamSnapshot: montenegro, mode: .team,
                                 clusterMappingConfirmed: true, clusterFlipped: true)

        // Re-picking the same pairing keeps the shirt-colour swap.
        #expect(MatchTeamQuickPick.change(picking: norway, for: .team1, in: roster)
                == .teams(home: norway.id, away: montenegro.id, swapsShirtColors: true))
        // A different Team 2 starts unswapped.
        let denmark = team("Danmark", .handball)
        #expect(MatchTeamQuickPick.change(picking: denmark, for: .team2, in: roster)
                == .teams(home: norway.id, away: denmark.id, swapsShirtColors: false))
        // A Team 1 from another sport drops the incompatible opponent.
        #expect(MatchTeamQuickPick.change(picking: brann, for: .team1, in: roster)
                == .teams(home: brann.id, away: nil, swapsShirtColors: false))
        // An individual-sport start list switches to an event.
        #expect(MatchTeamQuickPick.change(picking: marathon, for: .team1, in: roster) == .eventStartlist(marathon.id))
        // Clearing.
        #expect(MatchTeamQuickPick.change(picking: nil, for: .team2, in: roster)
                == .teams(home: norway.id, away: nil, swapsShirtColors: false))
        #expect(MatchTeamQuickPick.change(picking: nil, for: .team1, in: roster)
                == .teams(home: nil, away: montenegro.id, swapsShirtColors: false))
        // Team 2 can never be Team 1 itself.
        #expect(MatchTeamQuickPick.change(picking: norway, for: .team2, in: roster)
                == .teams(home: norway.id, away: nil, swapsShirtColors: false))
        // From an event, picking a team sport team starts a fresh match.
        let event = MatchRoster(folderURL: folder, homeTeamID: marathon.id, homeTeamSnapshot: marathon, mode: .event)
        #expect(MatchTeamQuickPick.change(picking: norway, for: .team1, in: event)
                == .teams(home: norway.id, away: nil, swapsShirtColors: false))
    }

    @Test("Candidates: Team 1 lists teams and start lists; Team 2 only compatible opponents")
    func candidatesFilter() {
        let norway = team("Norge", .handball, .women)
        let montenegro = team("Montenegro", .handball)
        let brann = team("Brann", .football)
        let marathon = team("Oslo Marathon", .athletics)
        let library = [norway, montenegro, brann, marathon]
        let roster = MatchRoster(folderURL: folder, homeTeamID: norway.id, homeTeamSnapshot: norway)

        let first = MatchTeamQuickPick.candidates(for: .team1, library: library, roster: roster, query: "")
        #expect(Set(first.teams.map(\.id)) == [norway.id, montenegro.id, brann.id])
        #expect(first.startLists.map(\.id) == [marathon.id])
        let second = MatchTeamQuickPick.candidates(for: .team2, library: library, roster: roster, query: "")
        #expect(second.teams.map(\.id) == [montenegro.id])
        #expect(second.startLists.isEmpty)
        let searched = MatchTeamQuickPick.candidates(for: .team1, library: library, roster: roster, query: "mon")
        #expect(searched.teams.map(\.id) == [montenegro.id])
    }

    @Test("A team created from the search text takes its category from the name or the opponent")
    func newTeamFromSearchText() throws {
        let norway = team("Norge", .handball, .women)
        let roster = MatchRoster(folderURL: folder, homeTeamID: norway.id, homeTeamSnapshot: norway)
        let typed = try #require(MatchTeamQuickPick.newTeam(named: "Montenegro (Kvinner)", for: .team2, roster: roster))
        #expect(typed.name == "Montenegro")
        #expect(typed.category == .women)
        #expect(typed.sport == .handball)
        let borrowed = try #require(MatchTeamQuickPick.newTeam(named: "Danmark", for: .team2, roster: roster))
        #expect(borrowed.name == "Danmark")
        #expect(borrowed.category == .women)
        #expect(MatchTeamQuickPick.newTeam(named: "  ", for: .team1, roster: roster) == nil)
        #expect(MatchTeamQuickPick.hasExactMatch("norge", in: [norway]))
    }
}

@Suite struct SportsMatchVariablesTests {
    private let folder = URL(fileURLWithPath: "/tmp/match")
    private func roster(category: TeamCategory? = .women) -> MatchRoster {
        let norway = Team(name: "Norge", primaryColor: TeamKitColor(r: 1, g: 0, b: 0), sport: .handball, category: category)
        let montenegro = Team(name: "Montenegro ", primaryColor: TeamKitColor(r: 0, g: 0, b: 1), sport: .handball, category: category)
        return MatchRoster(folderURL: folder, homeTeamID: norway.id, awayTeamID: montenegro.id,
                           homeTeamSnapshot: norway, awayTeamSnapshot: montenegro, mode: .team)
    }

    @Test("Match variables resolve from the folder's match setup")
    func resolvesFromRoster() {
        let values = SportsMatchVariables(roster: roster())
        #expect(values.resolving(in: "{team1}") == "Norge")
        #expect(values.resolving(in: "{team2}") == "Montenegro")
        #expect(values.resolving(in: "{match} ({teamCategory:nb})") == "Norge – Montenegro (kvinner)")
        #expect(values.resolving(in: "{teamCategory}") == "women")
        #expect(values.resolving(in: "{teamCategory:de} {unknown}") == "Frauen {unknown}")

        let unspecified = SportsMatchVariables(roster: roster(category: nil))
        #expect(unspecified.resolving(in: "{match}|{teamCategory}") == "Norge – Montenegro|")

        let event = MatchRoster(folderURL: folder,
                                homeTeamSnapshot: Team(name: "Holmenkollstafetten", primaryColor: TeamKitColor(r: 0, g: 1, b: 0), sport: .athletics, category: .mixed),
                                mode: .event)
        let eventValues = SportsMatchVariables(roster: event)
        #expect(eventValues.match == "Holmenkollstafetten")
        #expect(eventValues.team2 == "")
        #expect(eventValues.resolving(in: "{teamCategory:nb}") == "mixed")
        #expect(SportsMatchVariables(roster: nil).resolving(in: "{match}{team1}") == "")
    }

    @Test("Match tokens are recognised as variables, not typos")
    func tokensAreRecognised() {
        for token in ["{team1}", "{team2}", "{match}", "{teamCategory}", "{teamCategory:nb}", "{teamCategory:nb-NO}"] {
            #expect(SportsMatchVariables.isMatchToken(token))
            #expect(MetadataTemplatePlaceholderDetector.containsPlaceholder("Caption \(token)"))
            #expect(MetadataTemplatePlaceholderDetector.unrecognizedTokens(in: token).isEmpty)
        }
        #expect(!SportsMatchVariables.isMatchToken("{team3}"))
        #expect(!SportsMatchVariables.isMatchToken("{teamCategory:}"))
    }

    @Test("The span resolver writes match values with provenance, and keeps the token when not looked up")
    func spanResolver() {
        let resolver = VariableSpanResolver()
        var context = VariableSpanResolutionContext()
        context.applyAffixes = false
        context.sportsMatch = SportsMatchVariables(roster: roster())
        let result = resolver.resolveTemplate("{match}, {teamCategory:nb}", context: context)
        #expect(result.text == "Norge – Montenegro, kvinner")
        #expect(result.provenance.spans.map(\.variableToken) == ["{match}", "{teamCategory:nb}"])

        var notLookedUp = context
        notLookedUp.sportsMatch = nil
        #expect(resolver.resolveTemplate("{team1}", context: notLookedUp).text == "{team1}")

        // A later change of teams makes the span stale only when the setup was looked up.
        let span = result.provenance.spans[0]
        var changed = context
        changed.sportsMatch = SportsMatchVariables(team1: "Norge", team2: "Danmark", category: .women)
        #expect(resolver.evaluateStaleness(for: span, context: changed).isStale)
        #expect(!resolver.evaluateStaleness(for: span, context: notLookedUp).isStale)
    }

    @Test("Metadata-wide interpolation resolves match variables in every text field")
    func interpolatorResolvesFields() {
        var metadata = IPTCMetadata()
        metadata.title = "{match}"
        metadata.event = "Handball {teamCategory}"
        metadata.keywords = ["{team1}", "{team2}"]
        let resolved = PresetVariableInterpolator().resolvingSportsMatchVariables(
            in: metadata, values: SportsMatchVariables(roster: roster())
        )
        #expect(resolved.title == "Norge – Montenegro")
        #expect(resolved.event == "Handball women")
        #expect(resolved.keywords == ["Norge", "Montenegro"])
    }
}

@Suite struct MatchTeamSuggestionsTests {
    private let blue = TeamKitColor(r: 0.2, g: 0.4, b: 0.9)

    private func team(_ name: String, sport: TeamSport = .football, players: [RosterPlayer] = []) -> Team {
        Team(name: name, primaryColor: blue, sport: sport, roster: players)
    }

    @Test("Teams with players recognised in the folder are paired first, then neighbouring folders' matches")
    func recognisedTeamsThenRecentMatches() {
        let knownID = UUID()
        let home = team("Brann", players: [
            RosterPlayer(number: 7, playerName: "Ada Hansen"),
            RosterPlayer(number: 9, playerName: "Bo Lie", knownPersonID: knownID)
        ])
        let away = team("Vålerenga", players: [RosterPlayer(number: 10, playerName: "Cato Berg")])
        let handball = team("Kolstad", sport: .handball, players: [RosterPlayer(number: 3, playerName: "Dina Moe")])
        let other = team("Lyn")
        let library = [other, handball, away, home]

        let suggestions = MatchTeamSuggestions.suggestions(
            library: library,
            folderPersonNames: ["ada hansen", "Cato Berg", "Dina Moe"],
            folderKnownPersonIDs: [knownID],
            recentMatches: [
                RecentFolderMatch(homeTeamID: other.id, awayTeamID: home.id, folderName: "Older", lastUpdated: .distantPast),
                RecentFolderMatch(homeTeamID: home.id, awayTeamID: away.id, folderName: "Same pair", lastUpdated: Date()),
                RecentFolderMatch(homeTeamID: UUID(), awayTeamID: nil, folderName: "Deleted team", lastUpdated: Date())
            ]
        )

        // Brann (2) and Vålerenga (1) are paired; Kolstad plays handball, so it's no opponent.
        #expect(suggestions.map(\.home.name) == ["Brann", "Lyn"])
        #expect(suggestions.first?.away?.name == "Vålerenga")
        #expect(suggestions.first?.reason == .recognisedPlayers(3))
        // The same pairing from a neighbouring folder isn't offered twice; a deleted team is skipped.
        #expect(suggestions.last?.reason == .recentMatch(folderName: "Older"))
    }

    @Test("Nothing recognised and no neighbouring matches: no suggestions")
    func nothingToSuggest() {
        let suggestions = MatchTeamSuggestions.suggestions(
            library: [team("Brann", players: [RosterPlayer(number: 7, playerName: "Ada Hansen")])],
            folderPersonNames: ["Someone Else"], folderKnownPersonIDs: [], recentMatches: []
        )
        #expect(suggestions.isEmpty)
    }

    @Test("Neighbouring folders' matches are read from their match files, the current folder skipped")
    func readsNeighbouringFolders() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("match-suggestions-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appendingPathComponent("Match 2")
        let neighbour = root.appendingPathComponent("Match 1")
        let homeID = UUID(), awayID = UUID()
        for folder in [current, neighbour] {
            try FileManager.default.createDirectory(
                at: folder.appendingPathComponent(FaceDataStorageService.faceDataDirectoryName),
                withIntermediateDirectories: true)
        }
        var roster = MatchRoster(folderURL: neighbour)
        roster.homeTeamID = homeID
        roster.awayTeamID = awayID
        try JSONEncoder().encode(roster).write(to: MatchRosterService.fileURL(for: neighbour))
        var own = MatchRoster(folderURL: current)
        own.homeTeamID = UUID()
        try JSONEncoder().encode(own).write(to: MatchRosterService.fileURL(for: current))

        let fromShoot = await MatchTeamSuggestions.recentNeighbourMatches(around: current)
        #expect(fromShoot.map(\.folderName) == ["Match 1"])
        // A RAW subfolder looks next to its shoot folder, so it finds the same neighbour.
        let fromRAW = await MatchTeamSuggestions.recentNeighbourMatches(
            around: current.appendingPathComponent("RAW"))
        #expect(fromRAW.map(\.folderName) == ["Match 1"])
        #expect(fromShoot.first?.homeTeamID == homeID)
        #expect(fromShoot.first?.awayTeamID == awayID)
    }

    @Test("Face tiles show the number read on the shirt, unless that reading was rejected")
    func shirtNumbersPerFace() {
        func face(jersey: Int?) -> DetectedFace {
            var face = DetectedFace(id: UUID(), imageURL: URL(fileURLWithPath: "/tmp/a.jpg"),
                                    faceRect: .zero, featurePrintData: Data(), detectedAt: Date())
            face.jerseyNumber = jersey
            return face
        }
        let attached = face(jersey: nil), scanned = face(jersey: 4), rejected = face(jersey: 8), plain = face(jersey: nil)
        var rejectedClaim = NumberDetection(imageURL: rejected.imageURL, number: 8, numberConfidence: 1,
                                            boundingBox: .zero, associatedFaceID: rejected.id)
        rejectedClaim.claimState = .rejected
        let numbers = FaceRecognitionViewModel.shirtNumbers(
            faces: [attached, scanned, rejected, plain],
            detections: [
                NumberDetection(imageURL: attached.imageURL, number: 10, numberConfidence: 1,
                                boundingBox: .zero, associatedFaceID: attached.id),
                rejectedClaim
            ])
        #expect(numbers == [attached.id: 10, scanned.id: 4])
    }
}
