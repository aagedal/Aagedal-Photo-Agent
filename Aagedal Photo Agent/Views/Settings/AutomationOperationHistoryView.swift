import SwiftUI

struct AutomationOperationHistoryView: View {
    @State private var model: AutomationOperationHistoryModel?
    @State private var initializationFailed = false
    @State private var removal: AutomationOperationRegistry.Record?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Retained operations contain IDs, activity types, times and outcomes, without photo paths or metadata. Refresh to check their latest recorded state. A cancellation request does not confirm that work stopped.")
                .font(.caption).foregroundStyle(.secondary)
            if let model {
                HStack {
                    Button("Refresh") { Task { await model.refresh() } }
                        .accessibilityIdentifier("automation.refreshOperations")
                    if model.isLoading { ProgressView().controlSize(.small) }
                }
                .disabled(model.isLoading)
                if let message = model.message {
                    Text(verbatim: message).foregroundStyle(.red)
                        .accessibilityIdentifier("automation.operationHistoryError")
                }
                if model.records.isEmpty && !model.isLoading && model.message == nil {
                    Text("No retained operations").foregroundStyle(.secondary)
                }
                ForEach(model.records, id: \.id) { record in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: title(record.kind)).font(.headline)
                        Text(verbatim: record.id.uuidString.lowercased())
                            .font(.caption.monospaced()).textSelection(.enabled)
                        Text(verbatim: Self.status(record))
                            .accessibilityIdentifier("automation.operationStatus.\(record.id.uuidString.lowercased())")
                        if let progress = record.batchProgress {
                            Text(verbatim: Self.batchProgressText(progress))
                                .font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("automation.operationBatchProgress.\(record.id.uuidString.lowercased())")
                        }
                        Text("Last recorded \(record.updatedAt.formatted(date: .abbreviated, time: .standard))")
                            .font(.caption).foregroundStyle(.secondary)
                        if let resolution = record.recoveryResolution {
                            Text(resolution.disposition == .restored
                                ? "Original metadata restored; original publication was not verified."
                                : "Unchanged staging resolved; original publication was not verified.")
                                .accessibilityIdentifier("automation.operationRecoveryResolution.\(record.id.uuidString.lowercased())")
                                .font(.caption).foregroundStyle(.secondary)
                        } else if record.outcome == .recoveryRequired || record.outcome == .partialUncertain {
                            Text(verbatim: Self.recoveryGuidance(record))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if !record.isTerminal && record.cancellationRequestedAt == nil {
                            Button("Request Cancellation") { Task { await model.requestCancellation(record.id) } }
                                .accessibilityLabel("Request cancellation of operation \(record.id.uuidString.lowercased())")
                                .disabled(model.isLoading || model.message != nil)
                        }
                        if AutomationOperationHistoryService.canRemove(record) {
                            Button("Remove Record…", role: .destructive) { removal = record }
                                .accessibilityIdentifier("automation.removeOperation.\(record.id.uuidString.lowercased())")
                                .accessibilityLabel("Remove completed operation record \(record.id.uuidString.lowercased())")
                                .disabled(model.isLoading || model.message != nil)
                        }
                        Divider()
                    }
                }
            } else if initializationFailed {
                Text("Operation history is unavailable. Close and reopen Automation settings to retry.")
                    .foregroundStyle(.red)
            }
        }
        .task {
            guard model == nil else { return }
            do {
                let registry = try UITestPatchReviewFixture.operationRegistryForHistory()
                    ?? AutomationOperationRegistry(storageDirectory: AutomationOperationRegistry.defaultStorageDirectory())
                let value = AutomationOperationHistoryModel(service: AutomationOperationHistoryService(registry: registry))
                model = value
                await value.refresh()
            } catch { initializationFailed = true }
        }
        .confirmationDialog("Remove completed operation record?", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } })) {
            Button("Remove Record", role: .destructive) {
                if let record = removal, let model {
                    Task { await model.removeFinished(record.id) }
                }
                removal = nil
            }
            Button("Cancel", role: .cancel) { removal = nil }
        } message: {
            Text("This removes only the retained status record. It does not undo metadata changes or remove a pending draft.")
        }
    }

    private func title(_ kind: AutomationOperationRegistry.Kind) -> String {
        switch kind {
        case .iptcDraft: String(localized: "Pending metadata draft")
        case .iptcPatch: String(localized: "Published metadata patch")
        case .faceScan: String(localized: "Face scan")
        case .metadataTemplate: String(localized: "Metadata template")
        case .developTemplate: String(localized: "Develop template")
        case .voiceTranscription: String(localized: "Voice transcription")
        case .autoDraft: String(localized: "Auto Draft")
        case .ingest: String(localized: "Ingest")
        case .export: String(localized: "Export")
        }
    }

    nonisolated static func status(_ record: AutomationOperationRegistry.Record) -> String {
        switch record.outcome {
        case .verified:
            if record.kind == .voiceTranscription {
                return String(localized: "Editable transcript drafts saved and verified. Saved text is ready for metadata variables; IPTC metadata is unchanged.")
            }
            return record.kind == .iptcDraft ? String(localized: "Pending draft saved and verified; not published to the photo or XMP.") : String(localized: "Completed and verified.")
        case .failed: return String(localized: "Failed or refused.") + retainedTranscriptDrafts(record)
        case .cancelled: return String(localized: "Cancellation confirmed with no uncertain effects.") + retainedTranscriptDrafts(record)
        case .stale: return String(localized: "Stale operation; prepare a fresh plan.") + retainedTranscriptDrafts(record)
        case .partialUncertain, .recoveryRequired: return (record.recoveryResolution == nil
            ? String(localized: "Recovery required; effects are uncertain.")
            : String(localized: "Recovery required at original publication; publication was not verified.")) + retainedTranscriptDrafts(record)
        case nil: return (record.cancellationRequestedAt == nil
            ? String(localized: "Last recorded as \(record.state.rawValue). Current activity is not confirmed.")
            : String(localized: "Cancellation requested; waiting for a confirmed outcome.")) + retainedTranscriptDrafts(record)
        }
    }

    nonisolated private static func retainedTranscriptDrafts(_ record: AutomationOperationRegistry.Record) -> String {
        guard record.kind == .voiceTranscription, let progress = record.batchProgress else { return "" }
        let saved = progress.items.filter { $0.outcome == .draftSaved }.count
        let sentence = saved == 1
            ? String(localized: "1 editable transcript draft remains saved. Saved text is ready for metadata variables; IPTC metadata is unchanged.")
            : String(localized: "\(saved) editable transcript drafts remain saved. Saved text is ready for metadata variables; IPTC metadata is unchanged.")
        return " " + sentence
    }

    nonisolated static func recoveryGuidance(_ record: AutomationOperationRegistry.Record) -> String {
        if record.kind == .faceScan {
            return String(localized: "Preserve the face scan receipt and inspect saved face data, thumbnails and any partial reset before retrying. Cancellation does not undo committed effects. History does not grant scan consent or automatic repair.")
        }
        if record.kind == .voiceTranscription, record.batchProgress != nil {
            return String(localized: "Saved transcript drafts are retained. Inspect photos marked recovery required or last recorded as running before retrying; unfinished items are not confirmed as saved. Automatic repair is unavailable.")
        }
        return String(localized: "Inspect the affected photo and pending metadata before retrying. This record cannot establish whether a draft was saved. Automatic repair is unavailable; recovery evidence is retained.")
    }

    nonisolated static func batchProgressText(_ progress: AutomationOperationRegistry.BatchProgress) -> String {
        let items = progress.items.map { item in
            let status: String
            switch item.outcome {
            case .draftSaved: status = String(localized: "draft saved", comment: "Per-photo automation status")
            case .failed: status = String(localized: "failed", comment: "Per-photo automation status")
            case .stale: status = String(localized: "stale", comment: "Per-photo automation status")
            case .cancelled: status = String(localized: "cancelled", comment: "Per-photo automation status")
            case .recoveryRequired: status = String(localized: "recovery required", comment: "Per-photo automation status")
            case nil: status = item.state == .running
                ? String(localized: "last recorded running", comment: "Per-photo automation status")
                : item.state.rawValue
            }
            return String(localized: "Photo \(item.index + 1): \(status)")
        }.joined(separator: "; ")
        return String(localized: "\(progress.completedCount) of \(progress.itemCount) photos finished. \(items).")
    }
}
