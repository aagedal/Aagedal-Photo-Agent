import CoreGraphics
import Foundation
import Testing
@testable import Aagedal_Photo_Agent

/// The jersey button follows what a folder was scanned for when the folder is opened, so it is
/// back on after a relaunch in a folder scanned with jersey numbers.
@MainActor
@Suite("Jersey scan choice per folder")
struct JerseyScanChoiceTests {
    private func makeFolder(numbers: Bool, lens: FaceLens? = nil) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("JerseyChoice-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let photo = folder.appendingPathComponent("photo.jpg")
        try Data([1]).write(to: photo)
        let face = DetectedFace(id: UUID(), imageURL: photo,
                                faceRect: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.3),
                                featurePrintData: Data([4]), detectedAt: .distantPast)
        let group = FaceGroup(id: UUID(), name: nil, representativeFaceID: face.id, faceIDs: [face.id])
        let data = FolderFaceData(
            folderURL: folder, faces: [face], groups: [group], lastScanDate: .distantPast, scanComplete: true,
            scannedFiles: [photo.path: FileSignature(modificationDate: .distantPast, fileSize: 1)],
            embeddingVersion: FaceRecognitionDefaults.embeddingVersion,
            numberDetections: numbers ? [NumberDetection(imageURL: photo, number: 7, numberConfidence: 1, boundingBox: .zero)] : nil,
            activeLens: lens
        )
        try FaceDataStorageService().saveFaceData(data)
        return folder
    }

    private func makeViewModel() -> FaceRecognitionViewModel {
        FaceRecognitionViewModel(readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine(),
                                 faceModelAvailability: .available)
    }

    @Test("Opening a folder scanned for jersey numbers turns the jersey button on")
    func jerseyFolderTurnsItOn() async throws {
        let folder = try makeFolder(numbers: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let viewModel = makeViewModel()
        #expect(!viewModel.scanJerseysEnabled)
        viewModel.loadFaceData(for: folder, cleanupPolicy: .never)
        await viewModel.waitForCurrentFaceDataLoad()
        #expect(viewModel.faceData != nil)
        #expect(viewModel.scanJerseysEnabled)
    }

    @Test("A face-only folder leaves the button as it was, on or off")
    func faceOnlyFolderLeavesIt() async throws {
        let folder = try makeFolder(numbers: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let off = makeViewModel()
        off.loadFaceData(for: folder, cleanupPolicy: .never)
        await off.waitForCurrentFaceDataLoad()
        #expect(off.faceData != nil)
        #expect(!off.scanJerseysEnabled)

        let on = makeViewModel()
        on.scanJerseysEnabled = true
        on.loadFaceData(for: folder, cleanupPolicy: .never)
        await on.waitForCurrentFaceDataLoad()
        #expect(on.scanJerseysEnabled)
    }

    @Test("A jersey scan that found no numbers still counts, through the Sports lens it left")
    func sportsLensCounts() async throws {
        let folder = try makeFolder(numbers: false, lens: .sports)
        defer { try? FileManager.default.removeItem(at: folder) }
        let viewModel = makeViewModel()
        viewModel.loadFaceData(for: folder, cleanupPolicy: .never)
        await viewModel.waitForCurrentFaceDataLoad()
        #expect(viewModel.scanJerseysEnabled)
    }

    @Test("Reloading the open folder keeps the button off when it was turned off there")
    func sameFolderReloadRespectsChoice() async throws {
        let folder = try makeFolder(numbers: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let viewModel = makeViewModel()
        viewModel.loadFaceData(for: folder, cleanupPolicy: .never)
        await viewModel.waitForCurrentFaceDataLoad()
        #expect(viewModel.scanJerseysEnabled)

        viewModel.scanJerseysEnabled = false
        viewModel.loadFaceData(for: folder, cleanupPolicy: .never)
        await viewModel.waitForCurrentFaceDataLoad()
        #expect(!viewModel.scanJerseysEnabled)
    }
}
