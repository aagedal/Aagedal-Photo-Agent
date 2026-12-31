import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Inline workspace for managing and directly editing Structured Keyword lists
/// (My Keywords, custom PhotoMechanic-style trees, and IPTC Media Topics).
struct StructuredKeywordLibrarySettings: View {
    var pendingListID: String? = nil
    var navigationRequest: StructuredEditorNavigationRequest? = nil
    var onConsumeListSelection: (() -> Void)? = nil
    var onConsumeNavigationRequest: (() -> Void)? = nil

    @State private var library = StructuredKeywordLibrary.shared
    @State private var selectedListID: String = StructuredKeywordLibraryDocument.legacyID
    @State private var editorHasUnsavedChanges = false
    @State private var pendingListSwitchID: String?
    @State private var editorReloadTrigger = 0

    @State private var showingNewListPopover = false
    @State private var newName = ""
    @State private var renamingList: StructuredKeywordLibraryDocument.List?
    @State private var renameDraft = ""
    @State private var showingIPTCOptions = false

    @State private var feedback: String?
    @State private var importing = false
    @State private var importTask: Task<Void, Never>?
    @State private var listPendingDeletion: StructuredKeywordLibraryDocument.List?

    private var unavailable: Bool { library.isLoading || library.isSaving || library.hasReadFailure || importing }

    private var selectedCustomList: StructuredKeywordLibraryDocument.List? {
        guard selectedListID != StructuredKeywordLibraryDocument.legacyID else { return nil }
        return library.document.lists.first { $0.id == selectedListID }
    }

    var body: some View {
        VStack(spacing: 0) {
            listsBar
            Divider()
            inlineEditorArea
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: library.document.lists.map(\.id)) { _, ids in
            if selectedListID != StructuredKeywordLibraryDocument.legacyID,
               !ids.contains(selectedListID) {
                editorHasUnsavedChanges = false
                selectedListID = StructuredKeywordLibraryDocument.legacyID
            }
        }
        .onChange(of: library.version) { _, _ in
            if !editorHasUnsavedChanges {
                editorReloadTrigger &+= 1
            }
        }
        .onAppear {
            applyPendingListSelection()
        }
        .onChange(of: pendingListID) { _, _ in
            applyPendingListSelection()
        }
        .onDisappear {
            importTask?.cancel()
            importTask = nil
        }
        .alert(
            "Delete \u{201C}\(listPendingDeletion?.name ?? "")\u{201D}?",
            isPresented: Binding(
                get: { listPendingDeletion != nil },
                set: { if !$0 { listPendingDeletion = nil } }
            ),
            presenting: listPendingDeletion
        ) { list in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                let deletingSelected = (selectedListID == list.id)
                Task {
                    do {
                        if try await library.update({ document in
                            document.lists.removeAll { $0.id == list.id }
                            document.activeIDs.removeAll { $0 == list.id }
                        }) {
                            feedback = nil
                            if deletingSelected {
                                editorHasUnsavedChanges = false
                                selectedListID = StructuredKeywordLibraryDocument.legacyID
                            }
                        }
                    } catch {
                        feedback = error.localizedDescription
                    }
                }
            }
        } message: { _ in
            Text("The list and all its keywords are removed. Keywords already saved to photos are not changed. Export the list first if you may need it again.")
        }
        .alert(
            "Discard Unsaved Changes?",
            isPresented: Binding(
                get: { pendingListSwitchID != nil },
                set: { if !$0 { pendingListSwitchID = nil } }
            ),
            presenting: pendingListSwitchID
        ) { targetID in
            Button("Keep Editing", role: .cancel) {}
            Button("Discard & Switch", role: .destructive) {
                editorHasUnsavedChanges = false
                selectedListID = targetID
            }
        } message: { _ in
            Text("Save or revert your changes before switching to another structured keyword list, or discard them now.")
        }
        .onChange(of: pendingListSwitchID) { oldValue, newValue in
            if oldValue != nil && newValue == nil && selectedListID != oldValue {
                onConsumeNavigationRequest?()
            }
        }
        .sheet(item: $renamingList) { list in
            VStack(alignment: .leading, spacing: 12) {
                Text("Rename List")
                    .font(.headline)
                TextField("List name", text: $renameDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { commitRename(list) }
                HStack {
                    Spacer()
                    Button("Cancel") { renamingList = nil }
                        .keyboardShortcut(.cancelAction)
                    Button("Rename") { commitRename(list) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || unavailable)
                }
            }
            .padding(16)
            .frame(width: 320)
        }
    }

    // MARK: - Top Compact Lists Bar

    private var listsBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        editableListChip(
                            id: StructuredKeywordLibraryDocument.legacyID,
                            name: String(localized: "My Keywords"),
                            customList: nil
                        )

                        ForEach(library.document.lists) { list in
                            editableListChip(
                                id: list.id,
                                name: list.name,
                                customList: list
                            )
                        }
                    }
                    .padding(.vertical, 1)
                }

                Button {
                    newName = ""
                    showingNewListPopover = true
                } label: {
                    Label("New List", systemImage: "plus")
                }
                .controlSize(.small)
                .disabled(unavailable)
                .popover(isPresented: $showingNewListPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("New Structured Keyword List")
                            .font(.headline)
                        TextField("List name", text: $newName)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 240)
                            .onSubmit { createNewList() }
                        HStack {
                            Spacer()
                            Button("Cancel") { showingNewListPopover = false }
                            Button("Create") { createNewList() }
                                .buttonStyle(.borderedProminent)
                                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || unavailable)
                        }
                    }
                    .padding(12)
                }

                Button("Import .txt…", action: importList)
                    .controlSize(.small)
                    .disabled(unavailable)
                    .help("Import a PhotoMechanic-style .txt tree as a new list")
            }

            HStack(spacing: 10) {
                activeToggle(StructuredKeywordLibraryDocument.iptcID, name: String(localized: "IPTC Media Topics"))
                    .controlSize(.small)

                Text("Release \(library.iptcRelease)")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if library.isUpdatingIPTC {
                    ProgressView()
                        .controlSize(.mini)
                }

                Spacer(minLength: 8)

                if library.isLoading || importing {
                    ProgressView()
                        .controlSize(.mini)
                }

                Button {
                    showingIPTCOptions.toggle()
                } label: {
                    Label("List & IPTC Options", systemImage: "slider.horizontal.3")
                }
                .controlSize(.small)
                .popover(isPresented: $showingIPTCOptions, arrowEdge: .bottom) {
                    optionsPopover
                }
            }

            if let message = feedback ?? library.error {
                HStack(spacing: 8) {
                    Text(message)
                        .foregroundStyle(.red)
                        .font(.caption)
                    if library.hasReadFailure {
                        Button("Retry") {
                            Task {
                                await library.reload()
                                if !editorHasUnsavedChanges {
                                    editorReloadTrigger &+= 1
                                }
                            }
                        }
                        .controlSize(.mini)
                    }
                }
            } else if let iptcMessage = library.iptcUpdateMessage {
                Text(iptcMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
    }

    private func editableListChip(
        id: String,
        name: String,
        customList: StructuredKeywordLibraryDocument.List?
    ) -> some View {
        let isSelected = (selectedListID == id)
        let isActive = library.document.activeIDs.contains(id)

        return HStack(spacing: 5) {
            Toggle(isOn: Binding(
                get: { isActive },
                set: { active in commit { $0.setActive(id, active: active) } }
            )) {
                EmptyView()
            }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .controlSize(.small)
            .disabled(unavailable)
            .help(isActive ? "Enabled in keyword picker & autocomplete" : "Disabled in keyword picker & autocomplete")
            .accessibilityLabel("Enable \(name)")

            Button {
                requestSelectList(id)
            } label: {
                Text(name)
                    .font(.caption.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)

            if let customList {
                Menu {
                    Button("Rename…") {
                        renameDraft = customList.name
                        renamingList = customList
                    }
                    Divider()
                    Button("Delete List…", role: .destructive) {
                        listPendingDeletion = customList
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(unavailable)
                .accessibilityLabel("Actions for \(customList.name)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            isSelected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.05),
            in: RoundedRectangle(cornerRadius: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(isSelected ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.1), lineWidth: 1)
        )
    }

    private var optionsPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Active Lists")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Picker("Active lists", selection: Binding(get: { library.document.mode }, set: { mode in
                    commit { $0.setMode(mode) }
                })) {
                    Text("One list at a time").tag(StructuredKeywordLibraryDocument.SelectionMode.single)
                    Text("Multiple lists").tag(StructuredKeywordLibraryDocument.SelectionMode.multiple)
                }
                .labelsHidden()
                .disabled(unavailable)
                Text("Controls whether enabling a list keeps other lists enabled in the keyword picker and autocomplete.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("IPTC Media Topics")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Picker("IPTC language", selection: Binding(get: { library.document.languageOverride ?? "system" }, set: { language in
                    commit { $0.languageOverride = language == "system" ? nil : language }
                })) {
                    Text("Follow System (\(IPTCMediaTopicsLanguage.resolve(override: nil).displayName))").tag("system")
                    ForEach(IPTCMediaTopicsLanguage.allCases, id: \.rawValue) { language in
                        Text(language.displayName).tag(language.rawValue)
                    }
                }
                .disabled(unavailable)

                Text("Missing translations use English. Changing language does not modify keywords already saved to photos.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Toggle("Automatically update IPTC Media Topics", isOn: $library.automaticallyUpdateIPTC)
                HStack {
                    Button("Check for Updates") {
                        Task { await library.checkForIPTCUpdates() }
                    }
                    .disabled(library.isLoading || library.isUpdatingIPTC)
                    Spacer()
                    Link("IPTC Media Topics © IPTC · CC BY 4.0", destination: URL(string: "https://iptc.org/standards/media-topics/")!)
                        .font(.caption2)
                }
                Text("Checks weekly when the app runs. Updates include every available language and remain available offline.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    // MARK: - Inline Tree Editor

    @ViewBuilder
    private var inlineEditorArea: some View {
        if let customList = selectedCustomList {
            StructuredKeywordEditor(
                initialTree: library.customRoots[customList.id] ?? [],
                saveHandler: { tree in
                    guard library.document.lists.contains(where: { $0.id == customList.id }) else {
                        throw CocoaError(.fileNoSuchFile)
                    }
                    return try await library.update { document in
                        if let index = document.lists.firstIndex(where: { $0.id == customList.id }) {
                            document.lists[index].text = StructuredKeywordSerializer.serialize(tree)
                        }
                    }
                },
                title: customList.name,
                exportFilename: "\(customList.name).txt",
                isEmbedded: true,
                reloadTrigger: editorReloadTrigger,
                onUnsavedChangesChanged: { editorHasUnsavedChanges = $0 },
                navigationRequest: ((pendingListID == nil || pendingListID == selectedListID) && pendingListSwitchID == nil) ? navigationRequest : nil,
                onConsumeNavigationRequest: onConsumeNavigationRequest
            )
            .id(customList.id)
        } else {
            StructuredKeywordEditor(
                service: .legacy,
                title: String(localized: "My Keywords"),
                isEmbedded: true,
                reloadTrigger: editorReloadTrigger,
                onUnsavedChangesChanged: { editorHasUnsavedChanges = $0 },
                navigationRequest: ((pendingListID == nil || pendingListID == selectedListID) && pendingListSwitchID == nil) ? navigationRequest : nil,
                onConsumeNavigationRequest: onConsumeNavigationRequest
            )
            .id(StructuredKeywordLibraryDocument.legacyID)
        }
    }

    // MARK: - Helpers

    private func applyPendingListSelection() {
        guard let targetID = pendingListID else { return }
        onConsumeListSelection?()
        let resolvedID: String
        if targetID == StructuredKeywordLibraryDocument.legacyID
            || library.document.lists.contains(where: { $0.id == targetID }) {
            resolvedID = targetID
        } else {
            resolvedID = StructuredKeywordLibraryDocument.legacyID
        }
        requestSelectList(resolvedID)
    }

    private func requestSelectList(_ targetID: String) {
        guard targetID != selectedListID else { return }
        if editorHasUnsavedChanges {
            pendingListSwitchID = targetID
        } else {
            selectedListID = targetID
        }
    }

    private func createNewList() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let list = StructuredKeywordLibraryDocument.List(id: UUID().uuidString, name: name, text: "")
        showingNewListPopover = false
        Task {
            do {
                if try await library.update({ $0.lists.append(list); $0.setActive(list.id, active: true) }) {
                    newName = ""
                    feedback = nil
                    requestSelectList(list.id)
                }
            } catch {
                feedback = error.localizedDescription
            }
        }
    }

    private func commitRename(_ list: StructuredKeywordLibraryDocument.List) {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        renamingList = nil
        commit { document in
            if let index = document.lists.firstIndex(where: { $0.id == list.id }) {
                document.lists[index].name = trimmed
            }
        }
    }

    private func activeToggle(_ id: String, name: String) -> some View {
        Toggle(name, isOn: Binding(get: { library.document.activeIDs.contains(id) }, set: { active in
            commit { $0.setActive(id, active: active) }
        }))
        .disabled(unavailable)
    }

    private func commit(_ change: @escaping (inout StructuredKeywordLibraryDocument) -> Void) {
        Task {
            do { if try await library.update(change) { feedback = nil } }
            catch { feedback = error.localizedDescription }
        }
    }

    private func importList() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, .text]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Add a structured keyword list")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importing = true
        importTask = Task {
            defer { importing = false; importTask = nil }
            do {
                let result = try await TextFileImportService.shared.loadText(from: url, requestID: UUID())
                guard !Task.isCancelled, case .loaded(let snapshot) = result else { return }
                guard !StructuredKeywordParser.parseString(snapshot.text).isEmpty else { throw StructuredKeywordParserError.empty }
                let list = StructuredKeywordLibraryDocument.List(
                    id: UUID().uuidString, name: url.deletingPathExtension().lastPathComponent, text: snapshot.text)
                if try await library.update({ $0.lists.append(list); $0.setActive(list.id, active: true) }) {
                    feedback = nil
                    requestSelectList(list.id)
                }
            } catch { feedback = error.localizedDescription }
        }
    }
}
