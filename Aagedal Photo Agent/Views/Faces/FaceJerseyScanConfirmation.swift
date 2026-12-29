import AppKit

/// When faces are already scanned, offers to add jersey numbers to them. A combined rescan replaces
/// folder-local grouping decisions, so keep that choice explicit.
@MainActor
func confirmFaceAndJerseyScan(viewModel: FaceRecognitionViewModel, imageURLs: [URL], folderURL: URL) {
    guard !viewModel.isScanning, viewModel.faceModelAvailability.isAvailable else { return }
    let supportedURLs = imageURLs.filter { SupportedImageFormats.isSupported(url: $0) }
    if viewModel.canAddJerseyNumbers(to: folderURL) {
        let alert = NSAlert()
        alert.messageText = "Add Jersey Numbers?"
        alert.informativeText = "The faces in \(folderURL.lastPathComponent) are already scanned. Add jersey numbers and keep your face groups and names, or rescan everything and replace the face groups, folder-local names and jersey results. Your Known People library and photo metadata are preserved either way."
        alert.addButton(withTitle: "Add Jersey Numbers")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Rescan Faces + Jerseys")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            viewModel.addJerseyNumbers(imageURLs: supportedURLs, folderURL: folderURL)
        case .alertThirdButtonReturn:
            viewModel.scanFolder(imageURLs: supportedURLs, folderURL: folderURL, includeJerseyNumbers: true)
        default:
            break
        }
        return
    }
    let alert = NSAlert()
    alert.messageText = "Scan Faces + Jerseys?"
    alert.informativeText = "This scans all photos in \(folderURL.lastPathComponent) for faces and jersey numbers. Jersey OCR takes longer. Your Known People library and photo metadata are preserved."
    alert.alertStyle = .informational
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Scan Faces + Jerseys")
    guard alert.runModal() == .alertSecondButtonReturn else { return }
    viewModel.scanFolder(imageURLs: supportedURLs, folderURL: folderURL, includeJerseyNumbers: true)
}
