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
}
