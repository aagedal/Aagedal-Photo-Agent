import CoreGraphics
import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite struct AddJerseyNumbersTests {
    nonisolated private static func raw(_ value: Int, x: CGFloat, confidence: Float = 1) -> JerseyDetectionService.RawNumber {
        .init(value: value, confidence: confidence, box: CGRect(x: x, y: 0.3, width: 0.05, height: 0.05), color: nil)
    }

    nonisolated private static func face(_ url: URL, id: UUID = UUID()) -> DetectedFace {
        DetectedFace(id: id, imageURL: url, faceRect: CGRect(x: 0.4, y: 0.6, width: 0.1, height: 0.1),
                     featurePrintData: Data(), detectedAt: Date())
    }

    @Test func mergeOnlyAddsNumbersThatAreNew() {
        let photo = URL(fileURLWithPath: "/tmp/a.jpg")
        let numbered = Self.face(photo), plain = Self.face(photo)
        var corrected = NumberDetection(imageURL: photo, number: 21, numberConfidence: 1,
                                        boundingBox: Self.raw(1, x: 0.1).box, associatedFaceID: numbered.id)
        corrected.claimState = .rejected
        var data = FolderFaceData(
            folderURL: photo.deletingLastPathComponent(), faces: [numbered, plain], groups: [],
            lastScanDate: Date(), scanComplete: true, numberDetections: [corrected])

        let readings: [URL: [JerseyReading]] = [photo: [
            .init(raw: Self.raw(1, x: 0.1), faceID: numbered.id),   // the misread the user corrected
            .init(raw: Self.raw(7, x: 0.5), faceID: plain.id),      // new, on a face
            .init(raw: Self.raw(9, x: 0.7), faceID: numbered.id),   // that face already has a number
            .init(raw: Self.raw(4, x: 0.9), faceID: UUID()),        // its face was deleted meanwhile
        ]]
        JerseyReadingMerger.merge(readings, into: &data)
        #expect(data.numberDetections?.map(\.number) == [21, 9, 4])
        #expect(data.numberDetections?.first?.effectiveClaimState == .rejected)
        #expect(data.faces.map(\.jerseyNumber) == [nil, 7])

        // Scanning again adds nothing.
        JerseyReadingMerger.merge(readings, into: &data)
        #expect(data.numberDetections?.count == 3)
    }

    @Test func faceKeepsItsMostConfidentNumber() throws {
        let face = Self.face(URL(fileURLWithPath: "/tmp/a.jpg"))
        let size = CGSize(width: 1000, height: 1000)
        let torso = try #require(ClothingFeatureService().estimateTorsoRect(from: face.faceRect, imageSize: size))
        let inside = CGRect(x: torso.midX, y: torso.midY, width: 0.01, height: 0.01)
        let readings = JerseyReadingMerger.associate([
            .init(value: 1, confidence: 0.5, box: inside, color: nil),
            .init(value: 2, confidence: 1, box: inside, color: nil),
            .init(value: 3, confidence: 1, box: CGRect(x: 0.95, y: 0.95, width: 0.01, height: 0.01), color: nil),
        ], faces: [face], imageSize: size)
        #expect(readings.map(\.faceID) == [nil, face.id, nil])
    }

    @MainActor
    @Test func addingJerseysKeepsGroupsAndNames() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AddJerseys-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let photo = folder.appendingPathComponent("photo.jpg")
        try Data([1]).write(to: photo)
        let face = Self.face(photo)
        let viewModel = FaceRecognitionViewModel(
            readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine(),
            faceModelAvailability: .available,
            scanDetector: { _, _ in .init(faces: [(face, Data([1]))]) },
            jerseyDetector: { _, faces in
                [.init(raw: Self.raw(7, x: 0.4), faceID: faces.first?.id), .init(raw: Self.raw(9, x: 0.8), faceID: nil)]
            })
        viewModel.loadFaceData(for: folder, cleanupPolicy: .never)
        await viewModel.waitForCurrentFaceDataLoad()
        #expect(!viewModel.canAddJerseyNumbers(to: folder))
        _ = await viewModel.scheduleFolderScan(imageURLs: [photo], folderURL: folder).completion()
        let groupID = try #require(viewModel.faceData?.groups.first?.id)
        viewModel.nameGroup(groupID, name: "Nora")
        #expect(viewModel.canAddJerseyNumbers(to: folder))

        let completion = try #require(await viewModel.addJerseyNumbers(imageURLs: [photo], folderURL: folder).value)
        #expect(completion.outcome == .completed)
        #expect(completion.persistenceError == nil)
        #expect(!viewModel.isScanning)
        await viewModel.waitForCurrentFaceDataPersistence()
        let saved = try #require(FaceDataStorageService().loadFaceData(for: folder))
        for data in [saved, try #require(viewModel.faceData)] {
            #expect(data.faces.map(\.id) == [face.id])
            #expect(data.groups.map(\.id) == [groupID])
            #expect(data.groups.first?.name == "Nora")
            #expect(data.faces.first?.jerseyNumber == 7)
            #expect(data.numberDetections?.map(\.number) == [9])
            #expect(data.scanComplete)
        }
        #expect(viewModel.activeLens == .sports)
    }

    private actor Gate {
        private var isOpen = false
        func open() { isOpen = true }
        /// Gives up after a while, so a failing test can't hang the run.
        func wait() async {
            for _ in 0..<1_000 where !isOpen { try? await Task.sleep(for: .milliseconds(10)) }
        }
    }

    @MainActor
    @Test func numbersCanBeReviewedWhileTheScanRuns() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LiveJerseys-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Named so that file order is the opposite of the order the numbers arrive in.
        let early = folder.appendingPathComponent("z.jpg"), late = folder.appendingPathComponent("a.jpg")
        for photo in [early, late] { try Data([1]).write(to: photo) }
        let gate = Gate()
        let viewModel = FaceRecognitionViewModel(
            readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine(),
            faceModelAvailability: .available,
            scanDetector: { url, _ in .init(faces: [(Self.face(url), Data([1]))]) },
            jerseyDetector: { url, _ in
                if url.lastPathComponent == "a.jpg" { await gate.wait() }
                return [.init(raw: Self.raw(url.lastPathComponent == "a.jpg" ? 9 : 7, x: 0.8), faceID: nil)]
            })
        viewModel.loadFaceData(for: folder, cleanupPolicy: .never)
        await viewModel.waitForCurrentFaceDataLoad()
        _ = await viewModel.scheduleFolderScan(imageURLs: [early, late], folderURL: folder).completion()
        viewModel.matchRoster = MatchRoster(
            folderURL: folder,
            homeTeamSnapshot: Team(name: "Home", primaryColor: TeamKitColor(r: 1, g: 0, b: 0), sport: .handball,
                                   roster: [RosterPlayer(number: 7, playerName: "Seven"),
                                            RosterPlayer(number: 9, playerName: "Nine")]),
            awayTeamSnapshot: nil, mode: .team)

        let scan = viewModel.addJerseyNumbers(imageURLs: [early, late], folderURL: folder)
        for _ in 0..<500 where viewModel.sportsReviewItems.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(viewModel.isScanning)
        let first = try #require(viewModel.sportsReviewItems.first)
        #expect(viewModel.sportsReviewItems.count == 1)
        #expect(first.detection.resolvedPlayerName == "Seven")
        viewModel.confirmNumberClaim(first.id)
        #expect(viewModel.undoLastReviewStep() == first.id)
        #expect(viewModel.sportsReviewItems.map(\.id) == [first.id])
        await viewModel.waitForCurrentFaceDataPersistence()
        #expect(FaceDataStorageService().loadFaceData(for: folder)?.numberDetections?.isEmpty != false,
                "edits during the scan are saved by the scan, not beside it")

        await gate.open()
        let completion = try #require(await scan.value)
        #expect(completion.outcome == .completed)
        #expect(completion.persistenceError == nil)
        #expect(viewModel.sportsReviewItems.map(\.detection.number) == [7, 9], "the later photo joins the end")

        viewModel.confirmNumberClaim(first.id)
        await viewModel.waitForCurrentFaceDataPersistence()
        let saved = try #require(FaceDataStorageService().loadFaceData(for: folder))
        #expect(viewModel.errorMessage == nil)
        #expect(saved.numberDetections?.count == 2)
        #expect(saved.numberDetections?.first { $0.number == 7 }?.effectiveClaimState == .confirmed)
        #expect(saved.numberDetections?.first { $0.number == 9 }?.effectiveClaimState == .suggested)
    }

    @Test func numberDraggedOntoAPersonKeepsThatName() {
        let photo = URL(fileURLWithPath: "/tmp/a.jpg")
        let groupID = UUID()
        var face = Self.face(photo)
        face.groupID = groupID
        let group = FaceGroup(id: groupID, name: "Nora", representativeFaceID: face.id, faceIDs: [face.id])
        let dragged = NumberDetection(imageURL: photo, number: 1, numberConfidence: 1, boundingBox: Self.raw(1, x: 0.1).box,
                                      associatedFaceID: face.id, resolvedPlayerName: "Nora", claimState: .confirmed)
        let match = MatchRoster(
            folderURL: photo.deletingLastPathComponent(),
            homeTeamSnapshot: Team(name: "Home", primaryColor: TeamKitColor(r: 1, g: 0, b: 0),
                                   roster: [RosterPlayer(number: 11, playerName: "Nora")]),
            awayTeamSnapshot: nil, mode: .team)
        let result = FaceRecognitionViewModel.reconcileNumberClaims(
            faces: [face], groups: [group], existing: [dragged], resolver: PlayerResolver(), match: match,
            sideForColor: { _ in nil }, displayName: { $0.playerName })
        #expect(result.numbers.first?.effectiveClaimState == .confirmed)
        #expect(result.numbers.first?.resolvedPlayerName == "Nora")
    }
}
