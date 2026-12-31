import SwiftUI

// MARK: - Person Shown write status

/// Text for the face names' write status, shared by the face bar, the expanded face view and the
/// review queue.
extension FaceRecognitionViewModel.PersonShownWriteStatus {
    /// Tooltip for an Append Names button. Confirmed jersey players are not tracked, so with them
    /// around "All names are written" would be a promise the status cannot keep.
    func appendHelp(isScanning: Bool, hasUntrackedPlayers: Bool) -> String {
        if isScanning {
            return String(localized: "Wait for the scan to finish, then click Append Names to write names to photos")
        }
        if pendingPhotoCount == 0, hasUntrackedPlayers {
            return String(localized: "Append all named faces to photo metadata (Person Shown)")
        }
        return statusHelp ?? String(localized: "Append all named faces to photo metadata (Person Shown)")
    }

    private var statusHelp: String? {
        if pendingPhotoCount == 1 {
            return String(localized: "1 photo has names not yet written. Click to append them to Person Shown.")
        }
        if pendingPhotoCount > 1 {
            return String(localized: "\(pendingPhotoCount) photos have names not yet written. Click to append them to Person Shown.")
        }
        return hasNames ? String(localized: "All names are written to photos.") : nil
    }

    var accessibilityValue: String {
        if pendingPhotoCount == 1 { return String(localized: "1 photo waiting") }
        if pendingPhotoCount > 1 { return String(localized: "\(pendingPhotoCount) photos waiting") }
        return hasNames ? String(localized: "All names written") : ""
    }

    /// "12 people named · 140 photos written · 23 waiting".
    var summary: String {
        let people = namedPeopleCount == 1
            ? String(localized: "1 person named")
            : String(localized: "\(namedPeopleCount) people named")
        let written = writtenPhotoCount == 1
            ? String(localized: "1 photo written")
            : String(localized: "\(writtenPhotoCount) photos written")
        var parts = [people, written]
        if pendingPhotoCount > 0 {
            parts.append(String(localized: "\(pendingPhotoCount) waiting"))
        }
        return parts.joined(separator: " · ")
    }
}

/// Orange count while photos still wait for their names, a green checkmark once every name is
/// written, nothing while there are no names.
struct PersonShownWriteBadge: View {
    let status: FaceRecognitionViewModel.PersonShownWriteStatus

    var body: some View {
        if status.pendingPhotoCount > 0 {
            Text(status.pendingPhotoCount, format: .number)
                .font(.system(size: 9, weight: .bold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .frame(minWidth: 15, minHeight: 14)
                .background(Color.orange, in: Capsule())
                .accessibilityHidden(true)
        } else if status.hasNames {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .green)
                .accessibilityHidden(true)
        }
    }
}

/// Append Names for views outside the face bar: the expanded face view's toolbar and the empty
/// review queue. Same write path and guards as the face bar's button, but it only offers itself
/// while something is waiting (or, with the Sports lens, confirmed players whose writes are not
/// tracked may still be written).
struct AppendNamesButton: View {
    enum Style { case toolbar, compact }

    let viewModel: FaceRecognitionViewModel
    let images: [ImageFile]
    let folderURL: URL?
    var style: Style = .toolbar

    var body: some View {
        let status = viewModel.personShownWriteStatus(images: images)
        let isScanning = viewModel.isScanning(folderURL: folderURL)
        let isApplying = viewModel.isAppendingAllNames
        let hasWork = status.pendingPhotoCount > 0 || viewModel.hasConfirmedPlayersToAppend
        Button {
            guard !viewModel.isAppendingAllNames else { return }
            viewModel.applyAllNamesToMetadata(images: images, folderURL: folderURL)
        } label: {
            HStack(spacing: 4) {
                if isApplying {
                    ProgressView().controlSize(.small)
                } else if style == .toolbar {
                    Image(systemName: "person.badge.plus")
                }
                Text("Append Names")
            }
        }
        .controlSize(style == .compact ? .small : .regular)
        .overlay(alignment: .topTrailing) {
            PersonShownWriteBadge(status: status)
                .offset(x: 6, y: -6)
                .allowsHitTesting(false)
        }
        .disabled(isScanning || isApplying || !viewModel.canApplyAllNames || !hasWork)
        .help(status.appendHelp(isScanning: isScanning, hasUntrackedPlayers: viewModel.hasConfirmedPlayersToAppend))
        .accessibilityLabel(Text("Append Names"))
        .accessibilityValue(status.accessibilityValue)
        .accessibilityIdentifier("face.appendNames")
    }
}

/// The face bar's Append Names badge, tooltip and accessibility text. Reads the browser images
/// in its own body, so only this decoration (not the whole bar) follows browser row edits.
struct AppendNamesStatusDecoration: ViewModifier {
    let viewModel: FaceRecognitionViewModel
    let images: () -> [ImageFile]
    let isScanning: Bool

    func body(content: Content) -> some View {
        let status = viewModel.personShownWriteStatus(images: images())
        content
            .overlay(alignment: .topTrailing) {
                PersonShownWriteBadge(status: status)
                    .offset(x: -2, y: 2)
                    .allowsHitTesting(false)
            }
            .help(status.appendHelp(isScanning: isScanning, hasUntrackedPlayers: viewModel.hasConfirmedPlayersToAppend))
            .accessibilityLabel(Text("Append Names"))
            .accessibilityValue(status.accessibilityValue)
    }
}
