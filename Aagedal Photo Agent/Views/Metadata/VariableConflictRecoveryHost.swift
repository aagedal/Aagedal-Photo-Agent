import SwiftUI

/// This presentation lives outside the flush barrier that retained variable work can block.
struct VariableConflictRecoveryHost: View {
    let viewModel: MetadataViewModel

    var body: some View {
        MetadataConflictRecoveryHost(
            configuration: MetadataConflictRecoveryConfiguration(
                title: String(localized: "Review Unsaved Variable Edits"),
                exportDetailsDescription: String(localized: "You can export a recovery file first to keep a copy of the original values, the filled-in edits, history and save details, or discard these edits without exporting. Discard removes only these edits from Photo Agent; your photos, saved metadata and unsaved edits for other photos are kept."),
                emptyPhotosMessage: String(localized: "No unsaved variable edits are left to review."),
                accessibilityPrefix: "variable.conflictReview",
                discardWithoutBackupTitle: String(localized: "Discard Unsaved Variable Edits Without Backup?"),
                discardWithoutBackupMessagePrefix: String(localized: "These unsaved variable edits"),
                savePanelFilenameSuffix: "Variable Recovery.json",
                savePanelTitle: String(localized: "Export Retained Variable Edits"),
                recoveryPhotos: { viewModel.variableRecoveryPhotos },
                beginRecovery: { try await viewModel.beginVariableRecovery(for: $0) },
                exportRecovery: { try await viewModel.exportVariableRecovery($0, to: $1) },
                discardRecovery: { try await viewModel.discardVariableRecovery($0, receipt: $1) },
                endRecovery: { await viewModel.endVariableRecovery($0) }
            )
        )
    }
}
