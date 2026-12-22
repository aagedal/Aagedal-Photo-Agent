import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// This presentation lives outside the flush barrier that retained Primary Develop work can block.
struct PrimaryDevelopRecoveryHost: View {
    let viewModel: MetadataViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var review: VariableConflictSnapshot?
    @State private var receipt: VariableConflictExportReceipt?
    @State private var errorMessage: String?
    @State private var operation: UUID?
    @State private var lifetime: UUID?
    @State private var discardInFlight = false
    @State private var showingDiscardWithoutBackupConfirmation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Review Unsaved Develop Edits").font(.title2.bold())
                    if let review {
                        Text(review.photoURL.lastPathComponent).font(.headline)
                        Text(review.photoURL.path).font(.caption).textSelection(.enabled)
                        Text(review.reason).textSelection(.enabled)
                        Text("\(review.requestCount) unsaved \(review.requestCount == 1 ? "edit" : "edits") for this photo will be included if you export a recovery file.")
                        Text("You can export a recovery file first to keep a copy of the Develop settings, metadata, details of the original file, history and save details, or discard these edits without exporting. Discard removes only these edits from Photo Agent; your photos, saved metadata and unsaved edits for other photos are kept.")
                        if let receipt {
                            Label("Recovery file saved and checked", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text(receipt.exportURL.path).font(.caption).textSelection(.enabled)
                        } else {
                            Text("Optional: export a recovery file first, or discard directly without a backup.")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Choose a photo to review. Unsaved edits for the other photos are kept.")
                        ScrollView {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(viewModel.primaryDevelopRecoveryPhotos, id: \.self) { photo in
                                    Button { begin(photo) } label: {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(photo.lastPathComponent).font(.headline)
                                            Text(photo.path).font(.caption)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .accessibilityIdentifier("develop.conflictReview.photo.\(photo.path)")
                                }
                            }
                        }
                        .frame(maxHeight: 230)
                        if viewModel.primaryDevelopRecoveryPhotos.isEmpty {
                            Text("No unsaved Develop edits are left to review.").foregroundStyle(.secondary)
                        }
                    }
                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red).textSelection(.enabled)
                            .accessibilityIdentifier("develop.conflictReview.error")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 420)
            if operation != nil { ProgressView().controlSize(.small) }
            Divider()
            HStack {
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Spacer()
                if review != nil {
                    Button("Export Recovery File…", action: export)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("develop.conflictReview.export")
                    Button(receipt == nil ? "Discard Without Backup…" : "Discard These Edits", role: .destructive) {
                        if receipt == nil {
                            showingDiscardWithoutBackupConfirmation = true
                        } else {
                            discard()
                        }
                    }
                    .accessibilityIdentifier("develop.conflictReview.discard")
                }
            }
        }
        .padding(24)
        .frame(width: 680)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(operation != nil)
        .interactiveDismissDisabled(operation != nil)
        .accessibilityIdentifier("develop.conflictReview")
        .alert("Discard Unsaved Develop Edits Without Backup?", isPresented: $showingDiscardWithoutBackupConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Discard Edits", role: .destructive, action: discard)
        } message: {
            Text("These unsaved Develop edits for \(review?.photoURL.lastPathComponent ?? "this photo") will be permanently removed without saving a recovery file. Your photo, saved metadata, and unsaved edits for other photos will be kept.")
        }
        .onAppear {
            lifetime = UUID()
            operation = nil; review = nil; receipt = nil; errorMessage = nil
            discardInFlight = false
            showingDiscardWithoutBackupConfirmation = false
        }
        .onDisappear {
            lifetime = nil
            // The captured discard operation owns release through verification and editor cleanup.
            if !discardInFlight, let review { Task { await viewModel.endPrimaryDevelopRecovery(review) } }
        }
    }

    private func owns(_ id: UUID, _ expected: UUID) -> Bool {
        lifetime == expected && operation == id
    }

    private func begin(_ photo: URL) {
        guard operation == nil, let expected = lifetime else { return }
        let id = UUID(); operation = id; errorMessage = nil
        Task { @MainActor in
            do {
                let captured = try await viewModel.beginPrimaryDevelopRecovery(for: photo)
                guard owns(id, expected) else {
                    await viewModel.endPrimaryDevelopRecovery(captured)
                    return
                }
                review = captured; receipt = nil
            } catch {
                if owns(id, expected) { errorMessage = error.localizedDescription }
            }
            if owns(id, expected) { operation = nil }
        }
    }

    private func export() {
        guard operation == nil, let expected = lifetime, let review else { return }
        let id = UUID(); operation = id; errorMessage = nil
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "\(review.photoURL.lastPathComponent) Develop Recovery.json"
        panel.title = "Export Retained Develop Edits"
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            Task { @MainActor in
                guard owns(id, expected) else { return }
                defer { if owns(id, expected) { operation = nil } }
                guard response == .OK, let url = panel.url else { return }
                do {
                    let exported = try await viewModel.exportPrimaryDevelopRecovery(review, to: url)
                    guard owns(id, expected) else { return }
                    receipt = exported
                } catch {
                    guard owns(id, expected) else { return }
                    receipt = nil; errorMessage = error.localizedDescription
                }
            }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: completion) }
        else { panel.begin(completionHandler: completion) }
    }

    private func discard() {
        guard operation == nil, let expected = lifetime, let review else { return }
        let currentReceipt = receipt
        let id = UUID(); operation = id; errorMessage = nil
        discardInFlight = true
        Task { @MainActor in
            do {
                try await viewModel.discardPrimaryDevelopRecovery(review, receipt: currentReceipt)
                guard owns(id, expected) else { return }
                self.review = nil; self.receipt = nil; operation = nil; discardInFlight = false
                dismiss()
            } catch {
                guard owns(id, expected) else {
                    await viewModel.endPrimaryDevelopRecovery(review)
                    return
                }
                self.receipt = nil; errorMessage = error.localizedDescription; operation = nil; discardInFlight = false
            }
        }
    }

    private func cancel() {
        guard operation == nil, let expected = lifetime else { return }
        let id = UUID(); operation = id
        Task { @MainActor in
            if let review { await viewModel.endPrimaryDevelopRecovery(review) }
            guard owns(id, expected) else { return }
            self.review = nil; operation = nil
            dismiss()
        }
    }
}
