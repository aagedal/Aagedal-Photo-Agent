import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Scope

/// Restricts the import/export sheets to a subset of keyword lists so each
/// settings tab only manages its own lists (the Quick Lists tab handles the
/// quick lists; the Keywords tab handles approved + structured keywords).
enum KeywordListScope {
    /// All quick lists.
    case quickLists
    /// Approved keywords + the structured keyword tree.
    case keywords
    /// Everything (legacy / combined).
    case all

    func includes(_ key: KeywordListKey) -> Bool {
        switch self {
        case .all:
            return true
        case .quickLists:
            if case .quick = key { return true }
            return false
        case .keywords:
            switch key {
            case .approved, .structured, .structuredPersonShown, .structuredLibrary: return true
            case .quick: return false
            }
        }
    }

    var exportTitle: String {
        switch self {
        case .quickLists: return String(localized: "Export Quick Lists")
        case .keywords: return String(localized: "Export Keywords")
        case .all: return String(localized: "Export Keyword Lists")
        }
    }

    var importTitle: String {
        switch self {
        case .quickLists: return String(localized: "Import Quick Lists")
        case .keywords: return String(localized: "Import Keywords")
        case .all: return String(localized: "Import Keyword Lists")
        }
    }

    var exportFileName: String {
        switch self {
        case .quickLists: return "Quick Lists.zip"
        case .keywords: return "Keywords.zip"
        case .all: return "Keyword Lists.zip"
        }
    }

    /// Empty-state message shown when an archive has nothing for this scope.
    var emptyArchiveMessage: String {
        switch self {
        case .quickLists: return String(localized: "Archive contains no quick lists to import.")
        case .keywords: return String(localized: "Archive contains no keyword lists to import.")
        case .all: return String(localized: "Archive contains no lists to import.")
        }
    }
}

// MARK: - Export selection

/// Sheet that lets the user pick which lists go into the export bundle, then
/// writes the archive via `KeywordListsArchive.exportSelected`.
struct KeywordListsExportSheet: View {
    @Environment(\.dismiss) private var dismiss

    /// Restricts which lists this sheet offers (defaults to everything).
    var scope: KeywordListScope = .all

    /// Reported to the parent once the export completes (or fails). The caller
    /// is expected to surface this in its own UI.
    var onCompletion: (Result<Int, Error>) -> Void

    @State private var selection: Set<KeywordListKey> = []
    @State private var feedback: String?
    @State private var inventorySnapshot: KeywordListsArchiveInventorySnapshot?
    @State private var inventoryRoot: URL?
    @State private var inventoryError: String?
    @State private var inventoryTask: Task<Void, Never>?
    @State private var inventoryRequestID: UUID?
    @State private var exportTask: Task<Void, Never>?
    @State private var exportRequestID: UUID?

    /// Lists that actually have content in the store today and fall within
    /// `scope`. We never offer empty lists for export — the bundle should
    /// describe meaningful data only.
    private var availableEntries: [(key: KeywordListKey, count: Int)] {
        let keysByIdentifier = Dictionary(
            uniqueKeysWithValues: KeywordListsArchive.enumerateKeys().map { ($0.relativePath, $0) }
        )
        return (inventorySnapshot?.items ?? []).compactMap { item in
            guard let key = keysByIdentifier[item.identifier], scope.includes(key) else { return nil }
            return (key, item.entryCount)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(minWidth: 420, idealWidth: 480, minHeight: 380, idealHeight: 460)
        .onAppear { loadInventory() }
        .onDisappear {
            inventoryRequestID = nil
            inventoryTask?.cancel()
            inventoryTask = nil
            exportRequestID = nil
            exportTask?.cancel()
            exportTask = nil
        }
    }

    private var header: some View {
        HStack {
            Text(scope.exportTitle).font(.headline)
            Spacer()
            Text("\(selection.count) of \(availableEntries.count) selected")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var content: some View {
        if inventorySnapshot == nil, let inventoryError {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.orange)
                Text("Could not inspect lists").font(.headline)
                Text(inventoryError)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Button("Retry") { loadInventory() }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if inventorySnapshot == nil {
            ProgressView("Inspecting lists…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if availableEntries.isEmpty {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: "tray")
                    .font(.system(size: 30))
                    .foregroundStyle(.secondary)
                Text("No lists to export").font(.headline)
                Text("Add entries via the Quick Lists, Approved Keywords, or Structured Keywords editors, then come back.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                Section {
                    ForEach(availableEntries, id: \.key.relativePath) { entry in
                        Toggle(isOn: Binding(
                            get: { selection.contains(entry.key) },
                            set: { isOn in
                                if isOn { selection.insert(entry.key) }
                                else { selection.remove(entry.key) }
                            }
                        )) {
                            HStack {
                                Text(entry.key.displayName)
                                Spacer()
                                Text(entry.count == 1 ? String(localized: "1 entry") : String(localized: "\(entry.count) entries"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } footer: {
                    HStack {
                        Button("Select All") {
                            selection = Set(availableEntries.map { $0.key })
                        }
                        .buttonStyle(.borderless)
                        Button("Select None") {
                            selection.removeAll()
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    private var footer: some View {
        HStack {
            if let feedback {
                Text(feedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Export…") {
                runExport()
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(selection.isEmpty || inventorySnapshot == nil || exportRequestID != nil)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func loadInventory() {
        inventoryTask?.cancel()
        let requestID = UUID()
        inventoryRequestID = requestID
        inventorySnapshot = nil
        inventoryRoot = nil
        inventoryError = nil
        selection.removeAll()
        inventoryTask = Task {
            do {
                let root = try await KeywordListsStore.shared.resolveRootURL()
                try Task.checkCancellation()
                guard inventoryRequestID == requestID else { return }
                let candidates = KeywordListsArchive.inventoryCandidates(
                    for: KeywordListsArchive.enumerateKeys().filter(scope.includes),
                    rootURL: root
                )
                let result = try await KeywordListsArchiveInventoryService.shared.loadInventory(
                    candidates: candidates,
                    requestID: requestID
                )
                guard inventoryRequestID == requestID else { return }
                inventoryTask = nil
                inventoryRequestID = nil
                guard !Task.isCancelled else { return }
                guard KeywordListsStore.shared.currentRootURL == root else {
                    loadInventory()
                    return
                }
                switch result {
                case .loaded(let snapshot):
                    inventoryRoot = root
                    inventorySnapshot = snapshot
                    let keysByIdentifier = Dictionary(
                        uniqueKeysWithValues: KeywordListsArchive.enumerateKeys().map {
                            ($0.relativePath, $0)
                        }
                    )
                    selection = Set(snapshot.items.compactMap { keysByIdentifier[$0.identifier] })
                case .cancelled:
                    break
                }
            } catch {
                guard inventoryRequestID == requestID else { return }
                inventoryTask = nil
                inventoryRequestID = nil
                if !(error is CancellationError) {
                    inventoryError = error.localizedDescription
                }
            }
        }
    }

    private func runExport() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = scope.exportFileName
        panel.message = String(localized: "Export the selected lists as a single bundle")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        guard let inventorySnapshot else { return }
        guard inventoryRoot == KeywordListsStore.shared.currentRootURL else {
            loadInventory()
            return
        }
        exportTask?.cancel()
        let requestID = UUID()
        exportRequestID = requestID
        let request = KeywordListsArchive.exportRequest(
            from: inventorySnapshot,
            selecting: selection,
            destinationURL: url,
            requestID: requestID
        )
        feedback = String(localized: "Exporting \(url.lastPathComponent)…")
        exportTask = Task {
            do {
                let result = try await KeywordListsArchiveExportService.shared.export(request)
                guard exportRequestID == requestID else { return }
                exportTask = nil
                exportRequestID = nil
                switch result {
                case .exported(let commit):
                    onCompletion(.success(commit.exportedFileCount))
                    dismiss()
                case .cancelledBeforeCommit:
                    feedback = String(localized: "Export cancelled")
                }
            } catch {
                guard exportRequestID == requestID else { return }
                exportTask = nil
                exportRequestID = nil
                feedback = String(localized: "Export failed: \(error.localizedDescription)")
                onCompletion(.failure(error))
            }
        }
    }

}

// MARK: - Import selection

/// Sheet that reads an archive's manifest and lets the user pick a per-list
/// import mode (Replace / Append / Skip) before committing.
struct KeywordListsImportSheet: View {
    @Environment(\.dismiss) private var dismiss

    let source: URL
    /// Restricts which lists from the archive this sheet will import.
    var scope: KeywordListScope = .all
    var onCompletion: (Result<Int, Error>) -> Void

    @State private var preview: KeywordListsArchive.ManifestPreview?
    @State private var choices: [KeywordListKey: KeywordListsArchive.ImportMode] = [:]
    @State private var localCounts: [KeywordListKey: Int] = [:]
    @State private var loadError: String?
    @State private var feedback: String?
    @State private var previewTask: Task<Void, Never>?
    @State private var previewRequestID: UUID?
    @State private var importTask: Task<Void, Never>?
    @State private var importRequestID: UUID?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(minWidth: 500, idealWidth: 560, minHeight: 380, idealHeight: 500)
        .onAppear { loadPreview() }
        .onDisappear {
            cancelPreview()
            cancelImport()
        }
    }

    /// Archive entries that fall within this sheet's scope.
    private func scopedEntries(_ preview: KeywordListsArchive.ManifestPreview) -> [KeywordListsArchive.ManifestPreview.Entry] {
        preview.entries.filter { scope.includes($0.key) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(scope.importTitle).font(.headline)
                Spacer()
                if let preview {
                    let count = scopedEntries(preview).count
                    Text(count == 1 ? String(localized: "1 list in archive") : String(localized: "\(count) lists in archive"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Text(source.lastPathComponent)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var content: some View {
        if let loadError {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.orange)
                Text("Could not read archive").font(.headline)
                Text(loadError)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let preview, scopedEntries(preview).isEmpty {
            Text(scope.emptyArchiveMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let preview {
            List {
                Section {
                    ForEach(scopedEntries(preview)) { entry in
                        importRow(entry: entry)
                    }
                } footer: {
                    HStack(spacing: 8) {
                        Button("All: Replace") { applyToAll(.replace) }
                            .buttonStyle(.borderless)
                        Button("All: Append") { applyToAll(.append) }
                            .buttonStyle(.borderless)
                        Button("All: Skip") { applyToAll(.skip) }
                            .buttonStyle(.borderless)
                    }
                }
            }
            .listStyle(.inset)
        } else {
            ProgressView("Reading archive…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func importRow(entry: KeywordListsArchive.ManifestPreview.Entry) -> some View {
        let key = entry.key
        let localCount = localCounts[key] ?? 0
        let isStructured = (key == .structured || key == .structuredPersonShown)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(key.displayName)
                Text("\(entry.entryCount) in archive · \(localCount) local")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Picker("", selection: Binding(
                get: { choices[key] ?? defaultMode(for: key) },
                set: { choices[key] = $0 }
            )) {
                Text("Replace").tag(KeywordListsArchive.ImportMode.replace)
                if !isStructured {
                    Text("Append").tag(KeywordListsArchive.ImportMode.append)
                }
                Text("Skip").tag(KeywordListsArchive.ImportMode.skip)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
        }
        .padding(.vertical, 2)
    }

    private var footer: some View {
        HStack {
            if let feedback {
                Text(feedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Import") { runImport() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canImport || importTask != nil)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var canImport: Bool {
        guard let preview else { return false }
        let entries = scopedEntries(preview)
        guard !entries.isEmpty else { return false }
        return entries.contains { (choices[$0.key] ?? defaultMode(for: $0.key)) != .skip }
    }

    // MARK: - Logic

    private func loadPreview() {
        previewTask?.cancel()
        let requestID = UUID()
        previewRequestID = requestID
        preview = nil
        choices.removeAll()
        localCounts.removeAll()
        loadError = nil

        previewTask = Task {
            do {
                let result = try await KeywordListsArchivePreviewService.shared.loadPreview(
                    from: source,
                    requestID: requestID
                )
                guard previewRequestID == requestID else { return }

                switch result {
                case .loaded(let snapshot):
                    let loadedPreview = KeywordListsArchive.manifestPreview(from: snapshot.payload)
                    let scoped = scopedEntries(loadedPreview)
                    let root = try await KeywordListsStore.shared.resolveRootURL()
                    try Task.checkCancellation()
                    guard previewRequestID == requestID else { return }
                    let candidates = KeywordListsArchive.inventoryCandidates(
                        for: scoped.map(\.key), rootURL: root
                    )
                    let inventoryResult = try await KeywordListsArchiveInventoryService.shared.loadInventory(
                        candidates: candidates,
                        requestID: requestID
                    )
                    guard previewRequestID == requestID else { return }
                    try Task.checkCancellation()
                    guard KeywordListsStore.shared.currentRootURL == root else {
                        loadPreview()
                        return
                    }
                    guard case .loaded(let inventory) = inventoryResult else {
                        previewTask = nil
                        previewRequestID = nil
                        return
                    }
                    let keysByIdentifier = Dictionary(
                        uniqueKeysWithValues: scoped.map { ($0.key.relativePath, $0.key) }
                    )
                    localCounts = inventory.items.reduce(into: [:]) { result, item in
                        guard let key = keysByIdentifier[item.identifier] else { return }
                        result[key] = item.entryCount
                    }
                    preview = loadedPreview
                    // Only stage choices for in-scope entries; anything else stays absent
                    // from `choices` and therefore gets no destination route in the import request.
                    for entry in scoped {
                        choices[entry.key] = defaultMode(for: entry.key)
                    }
                case .cancelledBeforeInspection, .cancelledAfterInspection:
                    break
                }
                previewTask = nil
                previewRequestID = nil
            } catch is CancellationError {
                guard previewRequestID == requestID else { return }
                previewTask = nil
                previewRequestID = nil
            } catch {
                guard previewRequestID == requestID else { return }
                previewTask = nil
                previewRequestID = nil
                loadError = error.localizedDescription
            }
        }
    }

    private func cancelPreview() {
        previewTask?.cancel()
        previewTask = nil
        previewRequestID = nil
    }

    /// Sensible default: Append when there's something local to preserve, else
    /// Replace. The structured tree always defaults to Replace (Append isn't
    /// well-defined for the tab-indented format).
    private func defaultMode(for key: KeywordListKey) -> KeywordListsArchive.ImportMode {
        if key == .structured || key == .structuredPersonShown { return .replace }
        return (localCounts[key] ?? 0) > 0 ? .append : .replace
    }

    private func applyToAll(_ mode: KeywordListsArchive.ImportMode) {
        guard let preview else { return }
        for entry in scopedEntries(preview) {
            // `.append` doesn't apply to structured — fall back to Replace.
            if (entry.key == .structured || entry.key == .structuredPersonShown) && mode == .append {
                choices[entry.key] = .replace
            } else {
                choices[entry.key] = mode
            }
        }
    }

    private func runImport() {
        importTask?.cancel()
        let requestID = UUID()
        importRequestID = requestID
        let selectedChoices = choices
        let keysByIdentifier = Dictionary(
            uniqueKeysWithValues: choices.keys.map { ($0.relativePath, $0) }
        )
        feedback = String(localized: "Importing…")

        importTask = Task {
            let root: URL
            do {
                root = try await KeywordListsStore.shared.resolveRootURL()
                try Task.checkCancellation()
            } catch {
                guard importRequestID == requestID else { return }
                importTask = nil
                importRequestID = nil
                feedback = error is CancellationError
                    ? String(localized: "Import cancelled")
                    : String(localized: "Import failed: \(error.localizedDescription)")
                return
            }
            guard !Task.isCancelled, importRequestID == requestID else { return }
            let request = KeywordListsArchive.importRequest(
                from: source,
                choices: selectedChoices,
                requestID: requestID,
                rootURL: root
            )
            let result = await KeywordListsArchiveImportService.shared.importArchive(request)

            // A cancelled or superseded view request can still own durable writes because an
            // atomic coordinated write is non-preemptible. Always publish those store commits;
            // only the sheet's feedback/completion state is guarded by the current request ID.
            if let commit = result.durableCommit {
                publish(commit, keysByIdentifier: keysByIdentifier)
            }
            guard importRequestID == requestID else { return }
            importTask = nil
            importRequestID = nil
            guard !Task.isCancelled else { return }
            guard KeywordListsStore.shared.currentRootURL == root else {
                feedback = String(localized: "List storage changed during import. Reloading the preview…")
                loadPreview()
                return
            }

            switch result {
            case .committed(let commit):
                onCompletion(.success(commit.items.count))
                dismiss()
            case .cancelledBeforeAccess, .cancelledBeforeCommit:
                feedback = String(localized: "Import cancelled")
            case .cancelledAfterCommit(let commit):
                feedback = commit.items.count == 1
                    ? String(localized: "Import stopped after committing 1 list")
                    : String(localized: "Import stopped after committing \(commit.items.count) lists")
                onCompletion(.success(commit.items.count))
            case .failedBeforeCommit(_, _, let failure):
                feedback = String(localized: "Import failed: \(failure.localizedDescription)")
                onCompletion(.failure(failure))
            case .partiallyCommitted(let commit, let failure):
                feedback = commit.items.count == 1
                    ? String(localized: "Imported 1 list, then failed: \(failure.localizedDescription)")
                    : String(localized: "Imported \(commit.items.count) lists, then failed: \(failure.localizedDescription)")
                onCompletion(.failure(failure))
            }
        }
    }

    private func cancelImport() {
        importRequestID = nil
        importTask?.cancel()
        importTask = nil
    }

    private func publish(
        _ commit: KeywordListsArchiveImportCommit,
        keysByIdentifier: [String: KeywordListKey]
    ) {
        let store = KeywordListsStore.shared
        for item in commit.items {
            guard let key = keysByIdentifier[item.identifier],
                  store.currentURL(for: key) == item.destinationURL else { continue }
            store.recordExternalWrite(to: key)
        }
    }

}
