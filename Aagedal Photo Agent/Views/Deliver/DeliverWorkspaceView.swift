import AppKit
import SwiftUI

/// Scope of images targeted by the Deliver workspace.
enum DeliverSelectionScope: String, CaseIterable, Identifiable {
    case selected = "Selected"
    case rated = "Rated (★+)"
    case allVisible = "All Visible"

    var id: String { rawValue }
}

/// Unified Delivery workspace (View 5 of 6): inspect the export/upload queue, verify required
/// IPTC metadata, reference the linked mission's private contact & filing notes, and trigger
/// local export or FTP upload.
struct DeliverWorkspaceView: View {
    @Bindable var browserViewModel: BrowserViewModel
    let onAdvancedExport: ([URL]) -> Void
    let onRenderEdited: ([URL]) -> Void
    let onSaveAsJPEG: ([URL]) -> Void
    let onSaveAsPNG: ([URL]) -> Void
    let onRenderAndSign: ([URL]) -> Void
    let onUploadFTP: ([URL]) -> Void
    let onInspectInReview: (URL) -> Void

    @State private var scope: DeliverSelectionScope
    @State private var hasManualScopeSelection = false

    init(
        browserViewModel: BrowserViewModel,
        onAdvancedExport: @escaping ([URL]) -> Void,
        onRenderEdited: @escaping ([URL]) -> Void,
        onSaveAsJPEG: @escaping ([URL]) -> Void,
        onSaveAsPNG: @escaping ([URL]) -> Void,
        onRenderAndSign: @escaping ([URL]) -> Void,
        onUploadFTP: @escaping ([URL]) -> Void,
        onInspectInReview: @escaping (URL) -> Void
    ) {
        self.browserViewModel = browserViewModel
        self.onAdvancedExport = onAdvancedExport
        self.onRenderEdited = onRenderEdited
        self.onSaveAsJPEG = onSaveAsJPEG
        self.onSaveAsPNG = onSaveAsPNG
        self.onRenderAndSign = onRenderAndSign
        self.onUploadFTP = onUploadFTP
        self.onInspectInReview = onInspectInReview

        let allVisible = browserViewModel.visibleImages.filter(\.isImageFile)
        let selectedIDs = browserViewModel.selectedImageIDs
        let hasSelected = allVisible.contains { selectedIDs.contains($0.url) }
        if hasSelected {
            _scope = State(initialValue: .selected)
        } else {
            let hasRated = allVisible.contains { $0.starRating.rawValue > 0 }
            _scope = State(initialValue: hasRated ? .rated : .allVisible)
        }
    }

    private func defaultScopeForCurrentFolder() -> DeliverSelectionScope {
        let allVisible = browserViewModel.visibleImages.filter(\.isImageFile)
        let selectedIDs = browserViewModel.selectedImageIDs
        if allVisible.contains(where: { selectedIDs.contains($0.url) }) {
            return .selected
        }
        if allVisible.contains(where: { $0.starRating.rawValue > 0 }) {
            return .rated
        }
        return .allVisible
    }

    private struct QueueSnapshot {
        let selectedCount: Int
        let ratedCount: Int
        let allVisibleCount: Int
        let targetImages: [ImageFile]
        let missingMetadataCount: Int
        let firstMissingImage: ImageFile?

        var targetURLs: [URL] { targetImages.map(\.url) }
    }

    private func computeSnapshot() -> QueueSnapshot {
        let allVisible = browserViewModel.visibleImages.filter(\.isImageFile)
        let selectedIDs = browserViewModel.selectedImageIDs
        let selected = allVisible.filter { selectedIDs.contains($0.url) }
        let rated = allVisible.filter { $0.starRating.rawValue > 0 }
        let target: [ImageFile]
        switch scope {
        case .selected: target = selected
        case .rated: target = rated
        case .allVisible: target = allVisible
        }
        var missingCount = 0
        var firstMissing: ImageFile?
        for image in target {
            let meta = image.metadata
            let missingHeadline = meta?.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
            let missingDescription = meta?.description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
            if missingHeadline || missingDescription {
                missingCount += 1
                if firstMissing == nil { firstMissing = image }
            }
        }
        return QueueSnapshot(
            selectedCount: selected.count,
            ratedCount: rated.count,
            allVisibleCount: allVisible.count,
            targetImages: target,
            missingMetadataCount: missingCount,
            firstMissingImage: firstMissing
        )
    }

    var body: some View {
        let snapshot = computeSnapshot()
        HSplitView {
            queuePane(snapshot: snapshot)
                .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)

            deliveryInspectorPane(snapshot: snapshot)
                .frame(minWidth: 300, idealWidth: 340, maxWidth: 420, maxHeight: .infinity)
        }
        .onChange(of: browserViewModel.currentFolderURL) { _, _ in
            hasManualScopeSelection = false
            if !browserViewModel.isLoading {
                scope = defaultScopeForCurrentFolder()
            }
        }
        .onChange(of: browserViewModel.isLoading) { wasLoading, isLoading in
            if wasLoading, !isLoading, !hasManualScopeSelection {
                scope = defaultScopeForCurrentFolder()
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Left Queue Pane

    private func queuePane(snapshot: QueueSnapshot) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Deliver")
                        .font(.title2.weight(.semibold))
                    Text(queueSubtitle(count: snapshot.targetImages.count))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Picker("Scope", selection: Binding(
                    get: { scope },
                    set: { newValue in
                        if newValue != scope {
                            scope = newValue
                            hasManualScopeSelection = true
                        }
                    }
                )) {
                    Text("Selected (\(snapshot.selectedCount))").tag(DeliverSelectionScope.selected)
                    Text("Rated ★+ (\(snapshot.ratedCount))").tag(DeliverSelectionScope.rated)
                    Text("All (\(snapshot.allVisibleCount))").tag(DeliverSelectionScope.allVisible)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: 340)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            if snapshot.targetImages.isEmpty {
                ContentUnavailableView {
                    Label("No Photos in Delivery Queue", systemImage: "paperplane")
                } description: {
                    Text(browserViewModel.hasImages
                         ? "Switch the delivery scope above or select photos in Organize."
                         : "Open a folder with photos to export or upload via FTP.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical) {
                    LazyVStack(spacing: 6) {
                        ForEach(snapshot.targetImages, id: \.url) { image in
                            queueRow(for: image)
                        }
                    }
                    .padding(14)
                }
            }
        }
    }

    private func queueSubtitle(count: Int) -> String {
        let folder = browserViewModel.currentFolderName ?? String(localized: "No folder open")
        return count == 1
            ? String(localized: "1 photo queued · \(folder)")
            : String(localized: "\(count) photos queued · \(folder)")
    }

    private func queueRow(for image: ImageFile) -> some View {
        let headline = image.metadata?.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let desc = image.metadata?.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rating = image.starRating.rawValue
        let hasBasics = !headline.isEmpty && !desc.isEmpty

        return HStack(spacing: 10) {
            Image(systemName: hasBasics ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(hasBasics ? Color.green : Color.orange)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(image.filename)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    if rating > 0 {
                        Text(String(repeating: "★", count: min(5, rating)))
                            .font(.caption2)
                            .foregroundStyle(.yellow)
                    }
                    if image.hasPendingMetadataChanges {
                        Text("Pending")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                    }
                }
                Text(headline.isEmpty ? String(localized: "Missing headline") : headline)
                    .font(.caption)
                    .foregroundStyle(headline.isEmpty ? .orange : .secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button("Review") {
                onInspectInReview(image.url)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: - Right Inspector Pane

    private func deliveryInspectorPane(snapshot: QueueSnapshot) -> some View {
        let targetURLs = snapshot.targetURLs
        let targetCount = snapshot.targetImages.count
        return ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 14) {
                // Metadata Readiness Card
                GroupBox("Metadata Readiness") {
                    VStack(alignment: .leading, spacing: 8) {
                        if targetCount == 0 {
                            Text("No photos queued.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if snapshot.missingMetadataCount == 0 {
                            Label(
                                targetCount == 1
                                    ? String(localized: "All 1 queued photo has Headline & Description.")
                                    : String(localized: "All \(targetCount) queued photos have Headline & Description."),
                                systemImage: "checkmark.seal.fill"
                            )
                            .font(.caption)
                            .foregroundStyle(.green)
                        } else {
                            Label(
                                "\(snapshot.missingMetadataCount) of \(targetCount) missing Headline or Description.",
                                systemImage: "exclamationmark.triangle.fill"
                            )
                            .font(.caption)
                            .foregroundStyle(.orange)

                            if let first = snapshot.firstMissingImage {
                                Button("Fix First in Review (\(first.filename))") {
                                    onInspectInReview(first.url)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
                }

                // Export Actions Card
                GroupBox("Export Files") {
                    VStack(alignment: .leading, spacing: 8) {
                        Button {
                            onAdvancedExport(targetURLs)
                        } label: {
                            Label("Advanced Export…", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(targetURLs.isEmpty)

                        HStack(spacing: 8) {
                            Button("Save as JPEG") {
                                onSaveAsJPEG(targetURLs)
                            }
                            .buttonStyle(.bordered)
                            .frame(maxWidth: .infinity)
                            .disabled(targetURLs.isEmpty)

                            Button("Save as PNG") {
                                onSaveAsPNG(targetURLs)
                            }
                            .buttonStyle(.bordered)
                            .frame(maxWidth: .infinity)
                            .disabled(targetURLs.isEmpty)
                        }

                        Button {
                            onRenderEdited(targetURLs)
                        } label: {
                            Label("Render Edited to Folder", systemImage: "photo.stack")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(targetURLs.isEmpty)

                        Button {
                            onRenderAndSign(targetURLs)
                        } label: {
                            Label("Render & Sign (C2PA)", systemImage: "checkmark.shield")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(targetURLs.isEmpty)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
                }

                // FTP Upload Card
                GroupBox("FTP Upload") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Upload the queued photos directly to a configured agency or client FTP/FTPS destination.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Button {
                            onUploadFTP(targetURLs)
                        } label: {
                            Label(targetURLs.count == 1
                                  ? String(localized: "Upload 1 Photo via FTP…")
                                  : String(localized: "Upload \(targetURLs.count) Photos via FTP…"),
                                  systemImage: "icloud.and.arrow.up")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.teal)
                        .disabled(targetURLs.isEmpty)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
                }

                // Linked Mission Contacts & Notes Card (if present)
                if let context = browserViewModel.activeFolderMissionContext {
                    GroupBox("Linked Mission — \(context.missionTitle)") {
                        VStack(alignment: .leading, spacing: 8) {
                            let contacts = context.effectiveContacts
                            if !contacts.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(contacts.count == 1 ? String(localized: "Contact Person") : String(localized: "Contacts"))
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    ForEach(contacts) { contact in
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(contact.displaySummary)
                                                .font(.callout.weight(.medium))
                                            HStack(spacing: 8) {
                                                let cleanEmail = contact.email.trimmingCharacters(in: .whitespacesAndNewlines)
                                                if !cleanEmail.isEmpty {
                                                    Button {
                                                        var components = URLComponents()
                                                        components.scheme = "mailto"
                                                        components.path = cleanEmail
                                                        components.queryItems = [
                                                            URLQueryItem(name: "subject", value: context.missionTitle)
                                                        ]
                                                        if let url = components.url {
                                                            NSWorkspace.shared.open(url)
                                                        }
                                                    } label: {
                                                        Label("Mail", systemImage: "envelope")
                                                    }
                                                    .buttonStyle(.bordered)
                                                    .controlSize(.small)
                                                }
                                                let cleanPhone = contact.phone.filter { $0.isNumber || $0 == "+" }
                                                if !cleanPhone.isEmpty {
                                                    Button {
                                                        if let url = URL(string: "sms:\(cleanPhone)") {
                                                            NSWorkspace.shared.open(url)
                                                        }
                                                    } label: {
                                                        Label("Message", systemImage: "message")
                                                    }
                                                    .buttonStyle(.bordered)
                                                    .controlSize(.small)
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                            let notes = context.shootNotes.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !notes.isEmpty {
                                if !contacts.isEmpty {
                                    Divider()
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Shoot Notes (Private)")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Text(notes)
                                        .font(.caption)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(4)
                    }
                }
            }
            .padding(14)
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
    }
}
