import SwiftUI

/// This presentation lives outside the flush barrier that retained Primary Develop work can block.
struct PrimaryDevelopRecoveryHost: View {
    let viewModel: MetadataViewModel

    var body: some View {
        MetadataConflictRecoveryHost(
            configuration: MetadataConflictRecoveryConfiguration(
                title: String(localized: "Review Unsaved Develop Edits"),
                exportDetailsDescription: String(localized: "You can export a recovery file first to keep a copy of the Develop settings, metadata, details of the original file, history and save details, or discard these edits without exporting. Discard removes only these edits from Photo Agent; your photos, saved metadata and unsaved edits for other photos are kept."),
                emptyPhotosMessage: String(localized: "No unsaved Develop edits are left to review."),
                accessibilityPrefix: "develop.conflictReview",
                discardWithoutBackupTitle: String(localized: "Discard Unsaved Develop Edits Without Backup?"),
                discardWithoutBackupMessagePrefix: String(localized: "These unsaved Develop edits"),
                savePanelFilenameSuffix: "Develop Recovery.json",
                savePanelTitle: String(localized: "Export Retained Develop Edits"),
                recoveryPhotos: { viewModel.primaryDevelopRecoveryPhotos },
                beginRecovery: { try await viewModel.beginPrimaryDevelopRecovery(for: $0) },
                exportRecovery: { try await viewModel.exportPrimaryDevelopRecovery($0, to: $1) },
                discardRecovery: { try await viewModel.discardPrimaryDevelopRecovery($0, receipt: $1) },
                endRecovery: { await viewModel.endPrimaryDevelopRecovery($0) }
            )
        )
    }
}
