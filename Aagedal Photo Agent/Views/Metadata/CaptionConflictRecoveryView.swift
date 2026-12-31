import SwiftUI

/// Review is deliberately independent of the FIFO flush barrier it helps the user resolve.
struct CaptionConflictRecoveryView: View {
    let photoURL: URL
    let reason: String
    let requestCount: Int
    let exportURL: URL?
    let isBusy: Bool
    let errorMessage: String?
    let onExport: () -> Void
    let onDiscard: () -> Void
    let onCancel: () -> Void
    var title: String = String(localized: "Review Queued Caption Conflict")
    @State private var showingDiscardWithoutBackupConfirmation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.title2.bold())
            Text(photoURL.lastPathComponent)
                .font(.headline)
            Text(photoURL.path)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Text(reason)
                .textSelection(.enabled)
            Text(requestCount == 1
                ? String(localized: "1 queued edit for this photo will be included if you export a recovery file.")
                : String(localized: "\(requestCount) queued edits for this photo will be included if you export a recovery file."))
            Text("You can export the queued metadata and history to a recovery file first, or discard these edits without exporting. The saved photo, metadata files, and queued edits for other photos will be kept.")
            if let exportURL {
                Label("Recovery file saved and checked", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(exportURL.path)
                    .font(.caption)
                    .textSelection(.enabled)
            } else {
                Text("Optional: export a recovery file first, or discard directly without a backup.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("caption.conflictReview.error")
            }
            if isBusy { ProgressView().controlSize(.small) }
            Divider()
            Text("After discard, this photo's saved metadata will be reloaded if it is still open and its editor has not changed during review.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Export Recovery File…", action: onExport)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("caption.conflictReview.export")
                Button(exportURL == nil ? "Discard Without Backup…" : "Discard These Edits", role: .destructive) {
                    if exportURL == nil {
                        showingDiscardWithoutBackupConfirmation = true
                    } else {
                        onDiscard()
                    }
                }
                .accessibilityIdentifier("caption.conflictReview.discard")
            }
            .disabled(isBusy)
        }
        .padding(24)
        .frame(width: 650)
        .fixedSize(horizontal: false, vertical: true)
        .interactiveDismissDisabled(isBusy)
        .accessibilityIdentifier("caption.conflictReview")
        .alert("Discard Queued Edits Without Backup?", isPresented: $showingDiscardWithoutBackupConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Discard Edits", role: .destructive, action: onDiscard)
        } message: {
            Text("These queued edits for \(photoURL.lastPathComponent) will be permanently removed without saving a recovery file. Your photo, saved metadata, and queued edits for other photos will be kept.")
        }
    }
}
