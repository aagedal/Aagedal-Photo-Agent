import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Configuration for the shared conflict recovery sheet used by retained Primary Develop
/// and Variable edit queues.
struct MetadataConflictRecoveryConfiguration {
    let title: String
    let exportDetailsDescription: String
    let emptyPhotosMessage: String
    let accessibilityPrefix: String
    let discardWithoutBackupTitle: String
    let discardWithoutBackupMessagePrefix: String
    let savePanelFilenameSuffix: String
    let savePanelTitle: String
    let recoveryPhotos: @MainActor () -> [URL]
    let beginRecovery: @MainActor (URL) async throws -> VariableConflictSnapshot
    let exportRecovery: @MainActor (VariableConflictSnapshot, URL) async throws -> VariableConflictExportReceipt
    let discardRecovery: @MainActor (VariableConflictSnapshot, VariableConflictExportReceipt?) async throws -> Void
    let endRecovery: @MainActor (VariableConflictSnapshot) async -> Void
}

/// Shared presentation living outside the flush barrier that retained Develop or Variable work
/// can block.
struct MetadataConflictRecoveryHost: View {
    let configuration: MetadataConflictRecoveryConfiguration
    @Environment(\.dismiss) private var dismiss
    @State private var review: VariableConflictSnapshot?
    @State private var receipt: VariableConflictExportReceipt?
    @State private var errorMessage: String?
    @State private var operation: UUID?
    @State private var lifetime: UUID?
    @State private var discardInFlight = false
    @State private var showingDiscardWithoutBackupConfirmation = false

    var body: some View {
        let photos = configuration.recoveryPhotos()
        VStack(alignment: .leading, spacing: 16) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(configuration.title).font(.title2.bold())
                    if let review {
                        Text(review.photoURL.lastPathComponent).font(.headline)
                        Text(review.photoURL.path).font(.caption).textSelection(.enabled)
                        Text(review.reason).textSelection(.enabled)
                        if review.requestCount == 1 {
                            Text("1 unsaved edit for this photo will be included if you export a recovery file.")
                        } else {
                            Text("\(review.requestCount) unsaved edits for this photo will be included if you export a recovery file.")
                        }
                        Text(configuration.exportDetailsDescription)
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
                                ForEach(photos, id: \.self) { photo in
                                    Button { begin(photo) } label: {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(photo.lastPathComponent).font(.headline)
                                            Text(photo.path).font(.caption)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .accessibilityIdentifier("\(configuration.accessibilityPrefix).photo.\(photo.path)")
                                }
                            }
                        }
                        .frame(maxHeight: 230)
                        if photos.isEmpty {
                            Text(configuration.emptyPhotosMessage).foregroundStyle(.secondary)
                        }
                    }
                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red).textSelection(.enabled)
                            .accessibilityIdentifier("\(configuration.accessibilityPrefix).error")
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
                        .accessibilityIdentifier("\(configuration.accessibilityPrefix).export")
                    Button(receipt == nil ? String(localized: "Discard Without Backup…") : String(localized: "Discard These Edits"), role: .destructive) {
                        if receipt == nil {
                            showingDiscardWithoutBackupConfirmation = true
                        } else {
                            discard()
                        }
                    }
                    .accessibilityIdentifier("\(configuration.accessibilityPrefix).discard")
                }
            }
        }
        .padding(24)
        .frame(width: 680)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(operation != nil)
        .interactiveDismissDisabled(operation != nil)
        .accessibilityIdentifier(configuration.accessibilityPrefix)
        .alert(configuration.discardWithoutBackupTitle, isPresented: $showingDiscardWithoutBackupConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Discard Edits", role: .destructive, action: discard)
        } message: {
            Text("\(configuration.discardWithoutBackupMessagePrefix) for \(review?.photoURL.lastPathComponent ?? String(localized: "this photo")) will be permanently removed without saving a recovery file. Your photo, saved metadata, and unsaved edits for other photos will be kept.")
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
            if !discardInFlight, let review {
                let endRecovery = configuration.endRecovery
                Task { await endRecovery(review) }
            }
        }
    }

    private func owns(_ id: UUID, _ expected: UUID) -> Bool {
        lifetime == expected && operation == id
    }

    private func begin(_ photo: URL) {
        guard operation == nil, let expected = lifetime else { return }
        let id = UUID(); operation = id; errorMessage = nil
        let beginRecovery = configuration.beginRecovery
        let endRecovery = configuration.endRecovery
        Task { @MainActor in
            do {
                let captured = try await beginRecovery(photo)
                guard owns(id, expected) else {
                    await endRecovery(captured)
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
        let exportRecovery = configuration.exportRecovery
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "\(review.photoURL.lastPathComponent) \(configuration.savePanelFilenameSuffix)"
        panel.title = configuration.savePanelTitle
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            Task { @MainActor in
                guard owns(id, expected) else { return }
                defer { if owns(id, expected) { operation = nil } }
                guard response == .OK, let url = panel.url else { return }
                do {
                    let exported = try await exportRecovery(review, url)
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
        let discardRecovery = configuration.discardRecovery
        let endRecovery = configuration.endRecovery
        discardInFlight = true
        Task { @MainActor in
            do {
                try await discardRecovery(review, currentReceipt)
                guard owns(id, expected) else { return }
                self.review = nil; self.receipt = nil; operation = nil; discardInFlight = false
                dismiss()
            } catch {
                guard owns(id, expected) else {
                    await endRecovery(review)
                    return
                }
                self.receipt = nil; errorMessage = error.localizedDescription; operation = nil; discardInFlight = false
            }
        }
    }

    private func cancel() {
        guard operation == nil, let expected = lifetime else { return }
        let id = UUID(); operation = id
        let endRecovery = configuration.endRecovery
        Task { @MainActor in
            if let review { await endRecovery(review) }
            guard owns(id, expected) else { return }
            self.review = nil; operation = nil
            dismiss()
        }
    }
}
