import SwiftUI

/// Progress UI shared by the import sheet and the "Back Up Edited Files" sheet.
/// Shows split progress bars when a backup leg is active.
struct CopyProgressView: View {
    let title: String
    let primaryCopied: Int
    let totalFiles: Int
    let backupCopied: Int?
    let backupTotal: Int?
    let backupFailed: Int
    let verifiedCount: Int
    let mismatchedCount: Int
    let currentFile: String
    let isApplyingMetadata: Bool
    /// Metadata-phase progress (photos written of total). Ignored when the total is zero.
    var metadataProcessed: Int = 0
    var metadataTotal: Int = 0
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Spacer()

            Text(isApplyingMetadata ? String(localized: "Applying metadata…") : title)
                .font(.headline)

            VStack(alignment: .leading, spacing: 10) {
                if isApplyingMetadata && metadataTotal > 0 {
                    metadataRow
                }
                primaryRow
                if let backupCopied, let backupTotal {
                    backupRow(copied: backupCopied, total: backupTotal)
                }
                if verifiedCount > 0 || mismatchedCount > 0 {
                    verificationRow
                }
                if !currentFile.isEmpty && !isApplyingMetadata {
                    Text(currentFile)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: 360)

            Spacer()

            // Cancel only stops copying; files already copied are always finished, so
            // there is nothing left to cancel while metadata is applied.
            if isApplyingMetadata {
                Text("Finishing the files already copied…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Button("Cancel") {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .frame(maxWidth: .infinity)
        .padding()
    }

    @ViewBuilder
    private var primaryRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Primary")
                    .font(.caption.bold())
                Spacer()
                Text("\(primaryCopied) of \(totalFiles)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            ProgressView(value: progress(primaryCopied, totalFiles))
        }
    }

    @ViewBuilder
    private var metadataRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Metadata")
                    .font(.caption.bold())
                Spacer()
                Text("\(metadataProcessed) of \(metadataTotal)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            ProgressView(value: progress(metadataProcessed, metadataTotal))
        }
    }

    @ViewBuilder
    private func backupRow(copied: Int, total: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Backup")
                    .font(.caption.bold())
                Spacer()
                if backupFailed > 0 {
                    Text("\(copied) of \(total) — \(backupFailed) failed")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .monospacedDigit()
                } else {
                    Text("\(copied) of \(total)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            ProgressView(value: progress(copied, total))
                .tint(backupFailed > 0 ? .orange : .accentColor)
        }
    }

    @ViewBuilder
    private var verificationRow: some View {
        HStack(spacing: 6) {
            if mismatchedCount > 0 {
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundStyle(.red)
                Text("\(verifiedCount) verified, \(mismatchedCount) mismatch")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(.green)
                Text("\(verifiedCount) verified")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func progress(_ value: Int, _ total: Int) -> Double {
        guard total > 0 else { return 0 }
        return Double(value) / Double(total)
    }
}
