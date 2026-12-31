import AppKit
import SwiftUI

struct DevelopTemplateBatchRecoveryView: View {
    @State private var directory: URL?
    @State private var reviews: [DevelopTemplateBatchRecoveryReview] = []
    @State private var message: String?
    @State private var inspection: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var isLoading = false
    @State private var allowsMissingDirectory = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Choose the retained checkpoint folder to review interrupted Develop batches. Review preserves evidence. Applying edits again requires a new operation after checking the saved photos and metadata.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Review Managed Develop Recovery", action: inspectManaged)
                    .accessibilityIdentifier("develop.batchRecovery.managed")
                if let directory {
                    Button("Refresh") { inspect(directory, allowMissingDirectory: allowsMissingDirectory) }
                        .accessibilityIdentifier("develop.batchRecovery.refresh")
                }
            }.disabled(isLoading)
            Button("Choose Develop Recovery Folder…", action: choose)
                .accessibilityIdentifier("develop.batchRecovery.chooseFolder")
                .disabled(isLoading)
            if let directory { Text(verbatim: directory.path).font(.caption).textSelection(.enabled) }
            if isLoading { ProgressView().controlSize(.small) }
            if let message { Text(verbatim: message).accessibilityIdentifier("develop.batchRecovery.status") }
            ForEach(reviews) { review in
                DisclosureGroup {
                    if let issue = review.issue {
                        Text(verbatim: issueMessage(issue)).foregroundStyle(.orange)
                    }
                    if let templateID = review.templateID, let revision = review.templateRevision {
                        Text("Template \(templateID.uuidString), revision \(revision)").font(.caption)
                    }
                    if let sequence = review.sequence { Text("Checkpoint \(sequence)").font(.caption) }
                    if let unexpected = review.unexpectedReceiptID {
                        Text("Unexpected writer receipt: \(unexpected). Physical effects may have occurred; inspect the saved files before applying edits again.")
                            .foregroundStyle(.orange)
                        ForEach(review.unexpectedPhysicalEvidence, id: \.self) {
                            Text(verbatim: $0).font(.caption).foregroundStyle(.orange)
                        }
                        if let failure = review.unexpectedFailure { Text(verbatim: failure).font(.caption) }
                    }
                    if let failure = review.failure { Text(verbatim: failure).textSelection(.enabled) }
                    if let failure = review.retentionFailure {
                        Text("Checkpoint retention failed: \(failure)").foregroundStyle(.orange).textSelection(.enabled)
                    }
                    ForEach(review.photos) { photo in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: photo.imageURL.path).font(.caption).textSelection(.enabled)
                            Text(photoStatus(photo))
                            ForEach(photo.physicalEvidence, id: \.self) { Text(verbatim: $0).font(.caption) }
                            if let failure = photo.failure { Text(verbatim: failure).font(.caption) }
                        }.padding(.vertical, 4)
                    }
                } label: {
                    Text(verbatim: reviewLabel(review))
                        .font(.caption).textSelection(.enabled)
                }
                .accessibilityLabel(Text(verbatim: reviewLabel(review)))
                .accessibilityIdentifier("develop.batchRecovery.entry.\(review.id)")
            }
        }
        .onDisappear {
            generation = UUID(); inspection?.cancel(); inspection = nil; isLoading = false
            reviews = []; message = nil
        }
    }

    private func reviewLabel(_ review: DevelopTemplateBatchRecoveryReview) -> String {
        let status = review.issue == nil
            ? (review.outcome.map(Self.outcomeLabel) ?? String(localized: "unknown", comment: "Recovery checkpoint outcome is unknown"))
            : String(localized: "Inspection blocked")
        let suffix = review.needsReview ? " · " + String(localized: "Review required") : ""
        return "\(review.id) — \(status)\(suffix)"
    }

    private static func outcomeLabel(_ outcome: DevelopTemplateBatchExecutionResult.Outcome) -> String {
        switch outcome {
        case .prepared: String(localized: "prepared", comment: "Develop batch checkpoint outcome")
        case .running: String(localized: "running", comment: "Develop batch checkpoint outcome")
        case .completed: String(localized: "completed", comment: "Develop batch checkpoint outcome")
        case .failed: String(localized: "failed", comment: "Develop batch checkpoint outcome")
        case .cancelled: String(localized: "cancelled", comment: "Develop batch checkpoint outcome")
        case .recoveryRequired: String(localized: "recovery required", comment: "Develop batch checkpoint outcome")
        }
    }

    private func choose() {
        let expected = generation
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose Retained Develop Checkpoints")
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = false; panel.canCreateDirectories = false
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard generation == expected, response == .OK, let selected = panel.url else { return }
            directory = selected; inspect(selected)
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: completion) }
        else { panel.begin(completionHandler: completion) }
    }

    private func inspectManaged() {
        do {
            let selected = try DevelopTemplateBatchCheckpointStore.defaultStorageDirectory()
            directory = selected
            inspect(selected, allowMissingDirectory: true)
        } catch {
            message = String(localized: "The managed Develop recovery location is unavailable. Choose the retained checkpoint folder to inspect its evidence.")
        }
    }

    private func inspect(_ selected: URL, allowMissingDirectory: Bool = false) {
        guard !isLoading else { return }
        allowsMissingDirectory = allowMissingDirectory
        let request = UUID(); generation = request; isLoading = true; reviews = []; message = nil
        inspection = Task { @MainActor in
            let scoped = selected.startAccessingSecurityScopedResource()
            defer {
                if scoped { selected.stopAccessingSecurityScopedResource() }
                if generation == request { isLoading = false; inspection = nil }
            }
            do {
                let service = DevelopTemplateBatchRecoveryService(store: .init(directory: selected))
                let result = try await service.inspect(allowMissingDirectory: allowMissingDirectory)
                guard generation == request, !Task.isCancelled else { return }
                reviews = result
                message = result.isEmpty ? String(localized: "No retained Develop checkpoints found in this folder.") : String(localized: "Evidence inspected. Saved files have not been checked for changes since these checkpoints.")
            } catch AutomationOperationRegistry.Failure.capacity {
                guard generation == request, !Task.isCancelled else { return }
                message = String(localized: "This folder contains too many or too large retained checkpoints to inspect together. Retained evidence is unchanged.")
            } catch {
                guard generation == request, !Task.isCancelled else { return }
                message = String(localized: "Cannot inspect this checkpoint folder. It must be the original private folder, with no symbolic links. Check access and try again. Retained evidence is unchanged.")
            }
        }
    }

    private func issueMessage(_ issue: DevelopTemplateBatchCheckpointInventoryEntry.Issue) -> String {
        switch issue {
        case .corrupt: String(localized: "Unreadable or corrupt checkpoint or carrier journal evidence. Available evidence is shown below. Keep this entry for investigation.")
        case .newerVersion: String(localized: "This checkpoint requires another app version. Keep this entry for investigation.")
        case .unavailable: String(localized: "Some checkpoint or carrier journal evidence could not be inspected because of access, a symbolic link, or an active writer. Available evidence is shown below. Keep this entry and try again when writing stops.")
        }
    }

    private func photoStatus(_ photo: DevelopTemplateBatchRecoveryReview.Photo) -> String {
        if photo.active { return String(localized: "Write was in progress; physical effects are uncertain.") }
        if photo.completed == true { return String(localized: "Completed at checkpoint time.") }
        if photo.completed == false { return String(localized: "Writer returned without verified completion.") }
        return String(localized: "No writer receipt retained.")
    }
}

/// Durable captures remain historical evidence after relaunch; this view never
/// creates a native review capability or calls the writer.
struct DevelopTemplateBatchAdmissionView: View {
    @State private var directory: URL?
    @State private var reviews: [DevelopTemplateBatchAdmissionInspection] = []
    @State private var expanded: Set<UUID> = []
    @State private var message: String?
    @State private var inspection: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var isLoading = false
    @State private var cleanupPreview: DevelopTemplateBatchAdmissionCleanupPreview?
    @State private var showsCleanupConfirmation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Inspect retained Develop captures and their review disposition. These records cannot resume edits or restore consent. Saved photos and current authorization are not checked here. Cancelled captures can be retired after review; a permanent compact record prevents replay. Consumed and awaiting-review captures are kept.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Inspect Managed Develop Captures", action: inspectManaged)
                    .accessibilityIdentifier("develop.batchAdmission.managed")
                if let directory {
                    Button("Refresh") { inspect(directory) }
                        .accessibilityIdentifier("develop.batchAdmission.refresh")
                }
            }.disabled(isLoading)
            Button("Choose Develop Capture Folder…", action: choose)
                .accessibilityIdentifier("develop.batchAdmission.chooseFolder")
                .disabled(isLoading)
            if let directory {
                Button("Review Cancelled Capture Cleanup…") { prepareCleanup(directory) }
                    .accessibilityIdentifier("develop.batchAdmission.reviewCleanup")
                    .disabled(isLoading || !reviews.contains(where: { $0.state == .cancelled }))
                Text(verbatim: directory.path).font(.caption).textSelection(.enabled)
            }
            if isLoading { ProgressView().controlSize(.small) }
            if let message { Text(verbatim: message).accessibilityIdentifier("develop.batchAdmission.status") }
            ForEach(reviews) { review in
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        if !expanded.insert(review.id).inserted { expanded.remove(review.id) }
                    } label: {
                        Label("\(review.id.uuidString) — \(review.templateName) · \(stateLabel(review.state))",
                              systemImage: expanded.contains(review.id) ? "chevron.down" : "chevron.right")
                            .font(.caption)
                    }
                    .accessibilityIdentifier("develop.batchAdmission.entry.\(review.id.uuidString)")
                    .accessibilityValue(expanded.contains(review.id) ? "Expanded" : "Collapsed")
                    if expanded.contains(review.id) {
                        Text(stateExplanation(review.state))
                        Text("Template \(review.templateID.uuidString), revision \(review.templateRevision)")
                            .font(.caption).textSelection(.enabled)
                        Text("\(review.photos.count) ordered photos captured")
                        ForEach(review.photos) { photo in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: photo.url.path)
                                Text("Source revision: \(photo.sourceRevision)")
                                Text("XMP revision: \(photo.xmpRevision)")
                                Text("App metadata revision: \(photo.appRevision)")
                            }.font(.caption).textSelection(.enabled)
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showsCleanupConfirmation, onDismiss: { cleanupPreview = nil }) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Retire cancelled Develop captures?").font(.headline)
                Text("Retire \(cleanupPreview?.cancelledCount ?? 0) cancelled captures from this folder. Their template, photo paths and revision details will be removed. Compact permanent records prevent replay. Saved photos, physical recovery checkpoints and consumed or awaiting-review captures are kept.")
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(cleanupPreview?.cancelledCaptures ?? []) { capture in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: "\(capture.id.uuidString) — \(capture.templateName)")
                                Text("\(capture.photos.count) ordered photos captured")
                                ForEach(capture.photos) { photo in
                                    Text(verbatim: photo.url.path).font(.caption)
                                }
                            }.textSelection(.enabled)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { showsCleanupConfirmation = false; cleanupPreview = nil }
                        .keyboardShortcut(.cancelAction)
                    Button("Retire Cancelled Captures", role: .destructive) {
                        guard let directory, let cleanupPreview else { return }
                        showsCleanupConfirmation = false
                        retireCancelled(directory, preview: cleanupPreview)
                    }
                }
            }.padding(20).frame(width: 600, height: 420)
        }
        .onDisappear {
            generation = UUID(); inspection?.cancel(); inspection = nil
            isLoading = false; reviews = []; expanded = []; message = nil
            cleanupPreview = nil; showsCleanupConfirmation = false
        }
    }

    private func stateLabel(_ state: DevelopTemplateBatchAdmissionJournal.State) -> String {
        switch state {
        case .awaitingReview: String(localized: "Awaiting review at retention time")
        case .consumed: String(localized: "Review consumed")
        case .cancelled: String(localized: "Review cancelled")
        }
    }

    private func stateExplanation(_ state: DevelopTemplateBatchAdmissionJournal.State) -> String {
        switch state {
        case .awaitingReview:
            String(localized: "A capture was retained for native review. This historical record does not establish a current review or grant permission to write.")
        case .consumed:
            String(localized: "The review was consumed before consent or execution. This does not prove edits were written; inspect the separate Develop batch recovery checkpoints for physical outcomes.")
        case .cancelled:
            String(localized: "The review was cancelled. Its retained record prevents this capture from being admitted again.")
        }
    }

    private func inspectManaged() {
        do { inspect(try DevelopTemplateBatchAdmissionStore.defaultStorageDirectory()) }
        catch { message = String(localized: "The managed Develop capture location is unavailable. Choose the original private capture folder to inspect its evidence.") }
    }

    private func choose() {
        let expected = generation
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose Retained Develop Captures")
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = false; panel.canCreateDirectories = false
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard generation == expected, response == .OK, let selected = panel.url else { return }
            inspect(selected)
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: completion) }
        else { panel.begin(completionHandler: completion) }
    }

    private func prepareCleanup(_ selected: URL) {
        guard !isLoading else { return }
        let request = UUID(); generation = request; isLoading = true; message = nil
        inspection = Task { @MainActor in
            let scoped = selected.startAccessingSecurityScopedResource()
            defer {
                if scoped { selected.stopAccessingSecurityScopedResource() }
                if generation == request { isLoading = false; inspection = nil }
            }
            do {
                let preview = try await DevelopTemplateBatchAdmissionStore(directory: selected).prepareCancelledCleanup()
                guard generation == request, !Task.isCancelled else { return }
                guard preview.cancelledCount > 0 else {
                    message = String(localized: "No cancelled captures remain to retire. Refresh to inspect current history.")
                    return
                }
                guard preview.cancelledCount <= preview.availableTombstones else {
                    message = String(localized: "Permanent replay protection is at capacity. Cancelled capture evidence is unchanged.")
                    return
                }
                cleanupPreview = preview; showsCleanupConfirmation = true
            } catch {
                guard generation == request, !Task.isCancelled else { return }
                message = String(localized: "Cannot prepare cleanup for this capture journal. Retained evidence is unchanged.")
            }
        }
    }

    private func retireCancelled(_ selected: URL, preview: DevelopTemplateBatchAdmissionCleanupPreview) {
        guard !isLoading else { return }
        let request = UUID(); generation = request; isLoading = true; cleanupPreview = nil
        inspection = Task { @MainActor in
            let scoped = selected.startAccessingSecurityScopedResource()
            defer {
                if scoped { selected.stopAccessingSecurityScopedResource() }
                if generation == request { isLoading = false; inspection = nil }
            }
            do {
                try Task.checkCancellation()
                let store = DevelopTemplateBatchAdmissionStore(directory: selected)
                let count = try await store.cleanupCancelledReviews(preview)
                guard generation == request, !Task.isCancelled else { return }
                let result = try await store.inspect()
                guard generation == request, !Task.isCancelled else { return }
                reviews = result; expanded = []
                message = String(localized: "Retired \(count) cancelled captures. Permanent replay protection remains; saved photos and recovery checkpoints are unchanged.")
            } catch DevelopTemplateBatchAdmissionFailure.changedEvidence {
                guard generation == request, !Task.isCancelled else { return }
                message = String(localized: "Cancelled captures changed after review. Refresh and review cleanup again. No cleanup was performed.")
            } catch {
                guard generation == request, !Task.isCancelled else { return }
                message = String(localized: "Cleanup could not be verified. Refresh to inspect retained history before trying again.")
            }
        }
    }

    private func inspect(_ selected: URL) {
        guard !isLoading else { return }
        directory = selected
        let request = UUID(); generation = request; isLoading = true
        reviews = []; expanded = []; message = nil; cleanupPreview = nil
        inspection = Task { @MainActor in
            let scoped = selected.startAccessingSecurityScopedResource()
            defer {
                if scoped { selected.stopAccessingSecurityScopedResource() }
                if generation == request { isLoading = false; inspection = nil }
            }
            do {
                let result = try await DevelopTemplateBatchAdmissionStore(directory: selected).inspect()
                guard generation == request, !Task.isCancelled else { return }
                reviews = result
                message = result.isEmpty ? String(localized: "No retained Develop captures found in this folder.")
                    : String(localized: "Historical captures inspected. No current photo checks, consent or execution were performed.")
            } catch {
                guard generation == request, !Task.isCancelled else { return }
                message = String(localized: "Cannot inspect this capture journal. It must be the original private folder, with readable evidence and no symbolic links. Retained evidence is unchanged.")
            }
        }
    }
}
