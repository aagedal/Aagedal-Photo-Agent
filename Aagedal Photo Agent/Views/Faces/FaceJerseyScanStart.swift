import Foundation

/// Scans for faces and jersey numbers without asking first: a scan can be stopped. When the
/// faces are already scanned, new photos get faces and every photo gets its numbers read, keeping
/// face groups, names and number decisions. Only `forceFullScan` (Option+click, or the menu's
/// "Rescan Faces + Jerseys (Force Full)") starts over and replaces the face groups.
@MainActor
func startFaceAndJerseyScan(
    viewModel: FaceRecognitionViewModel, imageURLs: [URL], folderURL: URL, forceFullScan: Bool = false
) {
    guard !viewModel.isScanning, viewModel.faceModelAvailability.isAvailable else { return }
    let supportedURLs = imageURLs.filter { SupportedImageFormats.isSupported(url: $0) }
    if !forceFullScan, viewModel.canAddJerseyNumbers(to: folderURL) {
        viewModel.addJerseyNumbers(imageURLs: supportedURLs, folderURL: folderURL)
    } else {
        viewModel.scanFolder(
            imageURLs: supportedURLs, folderURL: folderURL,
            forceFullScan: forceFullScan, includeJerseyNumbers: true
        )
    }
}
