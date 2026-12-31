import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// In-app tree editor for the PhotoMechanic-style structured keywords list.
/// The user works only with words and relationships — the on-disk tab-indented
/// `{synonym}` / `[container]` syntax is rendered by `StructuredKeywordSerializer`
/// when the tree is saved, along with `#keyword` lines for related keywords.
///
/// Keyboard:
/// - Up / Down — change focused row
/// - Right / Left — expand / collapse a node with children (Left on a leaf jumps to parent)
/// - Return — add a sibling below the focused row
/// - Tab — indent (make a child of previous sibling)
/// - Shift-Tab — outdent (move out of parent)
/// - Backspace (when name empty) — delete the focused row
/// - Cmd-Enter — save and close
struct StructuredKeywordEditor: View {
    @Environment(\.dismiss) private var dismiss

    /// Which tree this editor loads and saves. Defaults to the keyword tree;
    /// the Person Shown editor passes `.personShown`.
    var service: StructuredKeywordService = .legacy
    /// Custom library lists use the same editor with a snapshot and coordinated save.
    var initialTree: [StructuredKeyword]? = nil
    var saveHandler: (([StructuredKeyword]) async throws -> Bool)? = nil
    /// Title shown in the editor header.
    var title: String = String(localized: "Structured Keywords")
    /// Capitalized noun for a leaf node, used in buttons/menus ("Add \(leafNoun)").
    var leafNoun: String = "Keyword"
    /// Default filename offered when exporting the tree.
    var exportFilename: String = "Structured Keywords.txt"
    /// Enables `#keyword` side payload editing for Person Shown trees.
    var supportsRelatedKeywords: Bool = false
    /// Enables `@title` role/title editing for Person Shown trees.
    var supportsTitles: Bool = false
    /// When true, renders directly inside a Settings pane (no modal sheet sizing or dismiss on Save/Cancel).
    var isEmbedded: Bool = false
    /// Bumped by an embedded host when the underlying list is externally imported or cleared.
    var reloadTrigger: Int = 0
    /// Notifies an embedded host whenever the dirty state changes.
    var onUnsavedChangesChanged: ((Bool) -> Void)? = nil
    /// Optional deep-link request to reveal or add an entry once the tree is loaded.
    var navigationRequest: StructuredEditorNavigationRequest? = nil
    /// Called once `navigationRequest` has been handled so it is not replayed on reload.
    var onConsumeNavigationRequest: (() -> Void)? = nil

    /// `leafNoun` is an English token ("Keyword" or "Name") chosen by the host. Every
    /// sentence that mentions it is a whole localized string per noun, so translators never
    /// have to inflect a spliced-in word. Unknown tokens fall back to the keyword wording.
    private var leafIsName: Bool { leafNoun == "Name" }

    private static var emptyNamePlaceholder: String {
        String(localized: "(empty)", comment: "Placeholder shown for a keyword row with no name")
    }

    private static var savedFeedback: String {
        String(localized: "Saved", comment: "Footer feedback after the list was saved")
    }

    private func leafCountText(_ count: Int) -> String {
        if leafIsName {
            return count == 1 ? String(localized: "1 name") : String(localized: "\(count) names")
        }
        return count == 1 ? String(localized: "1 keyword") : String(localized: "\(count) keywords")
    }

    private var addLeafTitle: String {
        leafIsName ? String(localized: "Add Name") : String(localized: "Add Keyword")
    }

    private var addChildLeafTitle: String {
        leafIsName ? String(localized: "Add Child Name") : String(localized: "Add Child Keyword")
    }

    private var convertToLeafTitle: String {
        leafIsName ? String(localized: "Convert to Name") : String(localized: "Convert to Keyword")
    }

    private struct MoveSheetRequest: Identifiable {
        let id: UUID
    }

    private struct EditorVisibleRow: Identifiable {
        let id: UUID
        let node: EditableStructuredKeyword
        let depth: Int
        let hasChildren: Bool
        let isExpanded: Bool
    }

    private enum RowPopover: Identifiable, Equatable {
        case title(UUID)
        case synonyms(UUID)
        case relatedKeywords(UUID)

        var id: String {
            switch self {
            case .title(let id): return "title:\(id.uuidString)"
            case .synonyms(let id): return "synonyms:\(id.uuidString)"
            case .relatedKeywords(let id): return "related:\(id.uuidString)"
            }
        }

        var nodeID: UUID {
            switch self {
            case .title(let id), .synonyms(let id), .relatedKeywords(let id):
                return id
            }
        }
    }

    /// The synthetic root whose `children` are the file's top-level nodes.
    @State private var root: EditableStructuredKeyword = EditableStructuredKeyword(name: "", kind: .container)
    @State private var expandedIDs: Set<UUID> = []
    @State private var cachedVisibleRows: [EditorVisibleRow] = []
    @State private var cachedKeywordCount: Int = 0
    @State private var focusedID: UUID?
    @State private var renamingID: UUID?
    @State private var activePopover: RowPopover?
    @State private var scrollRequestID: Int = 0
    @State private var searchText: String = ""
    @State private var dropTargetNodeID: UUID?
    @State private var isDropTargetRoot = false
    @State private var feedback: String?
    @State private var saveTask: Task<Void, Never>?
    @State private var isSaving = false
    @State private var isLoading = true
    @State private var importTask: Task<Void, Never>?
    @State private var importRequestID: UUID?
    @State private var exportTask: Task<Void, Never>?
    @State private var exportRequestID: UUID?
    /// Serialized tree as loaded, used to detect unsaved edits on Cancel.
    @State private var savedText: String?
    /// Lightweight dirty flag updated on tree mutations (avoids deep-copying & serializing the
    /// entire tree 4× per `body` render in embedded mode).
    @State private var hasUnsavedChanges = false
    @State private var showingDiscardConfirmation = false
    /// The managed file's text when this editor loaded; the save is refused if it changed since.
    @State private var baselineText: String?
    @State private var showingSaveConflict = false
    /// The row being moved with Move to Category…, while its picker sheet is open.
    @State private var moveRequest: MoveSheetRequest?
    @FocusState private var renameFieldFocused: Bool
    @FocusState private var searchFieldFocused: Bool

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool {
        !trimmedSearch.isEmpty
    }

    private var hasExactSearchMatch: Bool {
        guard isSearching else { return false }
        return findNode(matchingNameOrSynonym: trimmedSearch, in: root) != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if isCloudStorageUnavailable {
                Label("iCloud Drive is unavailable — changes can't be saved until it's back.",
                      systemImage: "icloud.slash")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
            Divider()
            toolbar
                .disabled(isLoading || isSaving)
            Divider()
            searchBar
                .disabled(isLoading || isSaving)
            Divider()
            treeList
                .disabled(isLoading || isSaving)
            Divider()
            footer
        }
        .frame(
            minWidth: isEmbedded ? 0 : 540,
            idealWidth: isEmbedded ? nil : 680,
            maxWidth: isEmbedded ? .infinity : nil,
            minHeight: isEmbedded ? 260 : 520,
            idealHeight: isEmbedded ? nil : 620,
            maxHeight: isEmbedded ? .infinity : nil
        )
        .task(id: reloadTrigger) {
            isLoading = true
            if initialTree == nil { await service.reload() }
            guard !Task.isCancelled else { return }
            load()
            feedback = initialTree == nil ? service.loadError : nil
            isLoading = false
        }
        .onChange(of: isLoading) { _, loading in
            if !loading {
                applyPendingNavigationRequestIfReady()
            }
        }
        .onChange(of: navigationRequest?.id) { _, _ in
            applyPendingNavigationRequestIfReady()
        }
        .onChange(of: expandedIDs) { _, _ in
            rebuildRowCache()
        }
        .onChange(of: searchText) { _, _ in
            rebuildRowCache()
        }
        .onChange(of: hasUnsavedChanges) { _, dirty in
            onUnsavedChangesChanged?(dirty)
        }
        .sheet(item: $moveRequest) { request in
            if let node = findNode(id: request.id, in: root) {
                MoveToCategorySheet(
                    rowName: node.name.isEmpty ? Self.emptyNamePlaceholder : node.name,
                    movesChildren: node.hasChildren,
                    destinations: root.moveDestinations(for: node),
                    onMove: { performMove(node, to: $0) },
                    onCreateCategory: { performMove(node, intoNewCategoryNamed: $0) },
                    onCancel: { moveRequest = nil }
                )
            }
        }
        .onDisappear {
            // Do not cancel an already-initiated saveTask: switching Settings tabs or closing
            // the Settings window right after clicking Save must allow the disk write to finish.
            importRequestID = nil
            importTask?.cancel()
            importTask = nil
            exportRequestID = nil
            exportTask?.cancel()
            exportTask = nil
        }
    }

    // MARK: - Sections

    private var header: some View {
        HStack(spacing: 8) {
            Text(title).font(.headline)
            if isDropTargetRoot {
                Text("Drop to move to top level")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
            }
            Spacer()
            Text(leafCountText(cachedKeywordCount))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(isDropTargetRoot ? Color.accentColor.opacity(0.08) : Color.clear)
        .overlay {
            if isDropTargetRoot {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(Color.accentColor, lineWidth: 1.5)
                    .padding(2)
            }
        }
        .dropDestination(for: String.self) { items, _ in
            handleDrop(items, into: root)
        } isTargeted: { targeted in
            isDropTargetRoot = targeted
        }
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            Button {
                addTopLevel(kind: .keyword)
            } label: {
                Label(addLeafTitle, systemImage: "tag")
            }
            .help(leafIsName ? String(localized: "Add a top-level name (⌘N)") : String(localized: "Add a top-level keyword (⌘N)"))
            .keyboardShortcut("n", modifiers: .command)
            Button {
                addTopLevel(kind: .container)
            } label: {
                Label("Add Category", systemImage: "folder")
            }
            .help("Add a top-level [bracketed] category that groups keywords without itself being one")
            Button {
                if let id = focusedID, let node = findNode(id: id, in: root) {
                    presentMoveSheet(for: node)
                }
            } label: {
                Label("Move To…", systemImage: "arrow.turn.up.right")
            }
            .help("Move the selected row and everything under it to another category (⇧⌘T)")
            .keyboardShortcut("t", modifiers: [.command, .shift])
            .disabled(focusedID == nil)
            Spacer()
            Button("Import from File…") { importFromFile() }
            Button("Export to File…") { exportToFile() }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(
                    supportsTitles
                        ? String(localized: "Search names, titles, or synonyms…")
                        : (leafIsName
                            ? String(localized: "Search names or synonyms…")
                            : String(localized: "Search keywords or synonyms…")),
                    text: $searchText
                )
                .textFieldStyle(.plain)
                .font(.callout)
                .focused($searchFieldFocused)
                .onSubmit { handleSearchSubmit() }
                .onExitCommand {
                    if isSearching {
                        clearSearchAndRevealFocus()
                    }
                }
                if !searchText.isEmpty {
                    Button {
                        clearSearchAndRevealFocus()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                    .help("Clear search")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))

            if isSearching {
                if hasExactSearchMatch {
                    Label("In list", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                        .fixedSize()
                } else {
                    Button {
                        quickAddFromSearch()
                    } label: {
                        Label("Add “\(trimmedSearch)”", systemImage: "plus.circle.fill")
                            .font(.caption)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help("Add \"\(trimmedSearch)\" to \(title)")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var treeList: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(cachedVisibleRows) { item in
                    row(for: item)
                        .id(item.id)
                }
            }
            .listStyle(.plain)
            .onChange(of: scrollRequestID) { _, _ in
                guard let targetID = focusedID else { return }
                // Newly expanded ancestor rows are inserted asynchronously by AppKit's List;
                // scroll once after layout and once more after table row insertion settles.
                Task { @MainActor in
                    await Task.yield()
                    proxy.scrollTo(targetID, anchor: .center)
                    try? await Task.sleep(for: .milliseconds(80))
                    guard focusedID == targetID else { return }
                    proxy.scrollTo(targetID, anchor: .center)
                }
            }
            .onKeyPress(.upArrow) { (searchFieldFocused || renamingID != nil || renameFieldFocused) ? .ignored : moveFocus(by: -1) }
            .onKeyPress(.downArrow) { (searchFieldFocused || renamingID != nil || renameFieldFocused) ? .ignored : moveFocus(by: +1) }
            .onKeyPress(.rightArrow) { (searchFieldFocused || renamingID != nil || renameFieldFocused) ? .ignored : expandOrDescend() }
            .onKeyPress(.leftArrow) { (searchFieldFocused || renamingID != nil || renameFieldFocused) ? .ignored : collapseOrAscend() }
            .onKeyPress(.return) { (searchFieldFocused || renamingID != nil || renameFieldFocused) ? .ignored : addSiblingViaShortcut() }
            .onKeyPress(.tab) { (searchFieldFocused || renamingID != nil || renameFieldFocused) ? .ignored : indentFocused() }
            .onKeyPress(keys: ["\u{19}"]) { _ in (searchFieldFocused || renamingID != nil || renameFieldFocused) ? .ignored : shiftTabOutdent() } // Shift-Tab
            .onKeyPress(.delete) { searchFieldFocused ? .ignored : deleteFocusedIfRenameEmpty() }
        }
        .overlay {
            if root.children.isEmpty {
                emptyState
            } else if isSearching, cachedVisibleRows.isEmpty {
                emptySearchState
            }
        }
    }

    private var emptySearchState: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text(leafIsName ? String(localized: "No matching names") : String(localized: "No matching keywords"))
                .font(.headline)
            Text("“\(trimmedSearch)” isn’t in this list yet.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                quickAddFromSearch()
            } label: {
                Label("Add “\(trimmedSearch)”", systemImage: "plus.circle.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 24)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "list.bullet.indent")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text(leafIsName ? String(localized: "No names yet") : String(localized: "No keywords yet"))
                .font(.headline)
            Group {
                if leafIsName {
                    Text("Click **Add Name** above (or press ⌘N) to start building your tree. Use Tab to indent a row as a child of the row above it.")
                } else {
                    Text("Click **Add Keyword** above (or press ⌘N) to start building your tree. Use Tab to indent a row as a child of the row above it.")
                }
            }
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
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
            } else if isEmbedded, hasUnsavedChanges {
                Text("Unsaved changes")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Spacer()
            if isEmbedded {
                Button("Revert") { requestCancel() }
                    .disabled(!hasUnsavedChanges || isLoading || isSaving)
                Button(isSaving ? String(localized: "Saving…") : String(localized: "Save")) { save() }
                    .disabled(
                        !hasUnsavedChanges
                            || isLoading
                            || isSaving
                            || (initialTree == nil && service.hasReadFailure)
                    )
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
            } else {
                Button("Cancel") { requestCancel() }
                    .keyboardShortcut(.cancelAction)
                Button(isSaving ? String(localized: "Saving…") : String(localized: "Save")) { save() }
                    .disabled(isLoading || isSaving || (initialTree == nil && service.hasReadFailure))
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .alert("Discard Changes?", isPresented: $showingDiscardConfirmation) {
            Button("Keep Editing", role: .cancel) {}
            Button("Discard", role: .destructive) {
                if isEmbedded {
                    reloadDiscardingEdits()
                } else {
                    dismiss()
                }
            }
        } message: {
            Text("Your unsaved changes to \u{201C}\(title)\u{201D} will be lost.")
        }
        .alert("\(title) Changed Elsewhere", isPresented: $showingSaveConflict) {
            Button("Keep Editing", role: .cancel) {}
            Button("Reload") { reloadDiscardingEdits() }
            Button("Overwrite", role: .destructive) { save(overwriting: true) }
        } message: {
            Text("The list was changed elsewhere after you opened it (for example on another Mac). Reload to see the current list and discard your edits, or Overwrite to replace it with your version.")
        }
    }

    /// List sync is on but iCloud is unreachable, so the tree shown is the local fallback and
    /// saving is refused.
    private var isCloudStorageUnavailable: Bool {
        if initialTree == nil { return service.isCloudStorageUnavailable }
        let store = KeywordListsStore.shared
        return store.iCloudEnabled && !store.isSettledRoute(store.currentURL(for: .structuredLibrary))
    }

    private func reloadDiscardingEdits() {
        isLoading = true
        Task {
            if initialTree == nil { await service.reload() }
            load()
            feedback = initialTree == nil ? service.loadError : nil
            isLoading = false
        }
    }

    // MARK: - Row

    @ViewBuilder
    private func row(for item: EditorVisibleRow) -> some View {
        let node = item.node
        let isFocused = (focusedID == item.id)
        let isRenaming = (renamingID == item.id)
        let isDropTarget = (dropTargetNodeID == item.id)
        let rowPopover: RowPopover? = (activePopover?.nodeID == item.id) ? activePopover : nil
        HStack(spacing: 4) {
            if item.depth > 0 {
                Spacer().frame(width: CGFloat(item.depth) * 16)
            }
            if item.hasChildren {
                Button {
                    toggleExpand(node)
                } label: {
                    Image(systemName: item.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.isExpanded ? String(localized: "Collapse \(node.name)") : String(localized: "Expand \(node.name)"))
                .accessibilityValue(item.isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed"))
                .help(item.isExpanded ? String(localized: "Collapse \(node.name)") : String(localized: "Expand \(node.name)"))
            } else {
                Spacer().frame(width: 12)
            }

            // Kind icon (also a button to toggle keyword <-> category)
            Button {
                node.kind = node.isKeyword ? .container : .keyword
                if node.isContainer {
                    node.title = nil
                }
                markMutated()
            } label: {
                Image(systemName: node.isContainer ? "folder" : "tag")
                    .foregroundStyle(node.isContainer ? .secondary : .primary)
                    .font(.caption)
                    .frame(width: 14)
            }
            .buttonStyle(.plain)
            .help(node.isContainer
                ? String(localized: "Category (won't be applied as a keyword). Click to make it a keyword.")
                : String(localized: "Keyword. Click to make it a category."))
            .accessibilityLabel(node.isContainer ? String(localized: "Make \(node.name) a keyword") : String(localized: "Make \(node.name) a category"))

            // Name
            if isRenaming {
                TextField("Name", text: Binding(
                    get: { node.name },
                    set: {
                        if node.name != $0 {
                            node.name = $0
                            markMutated(structureChanged: false)
                        }
                    }
                ), onCommit: {
                    renamingID = nil
                })
                .textFieldStyle(.plain)
                .focused($renameFieldFocused)
                .onAppear { renameFieldFocused = true }
                .onSubmit { renamingID = nil }
                .onExitCommand { cancelRename(node) }
            } else {
                Text(node.name.isEmpty ? Self.emptyNamePlaceholder : node.name)
                    .foregroundStyle(node.name.isEmpty ? .secondary : (node.isContainer ? .secondary : .primary))
                    .italic(node.isContainer)
                    .onTapGesture(count: 2) { startRename(node) }
            }

            // Title badge (Person Shown)
            if supportsTitles, !node.isContainer {
                if let personTitle = node.title, !personTitle.isEmpty {
                    Button {
                        activePopover = .title(node.id)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "person.text.rectangle")
                                .font(.system(size: 9))
                            Text(personTitle)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .font(.caption2)
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Title: \(personTitle) — click to edit")
                    .accessibilityLabel("Edit title \(personTitle) for \(node.name)")
                } else if isFocused && !isRenaming {
                    Button {
                        activePopover = .title(node.id)
                    } label: {
                        Text("+ title")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.secondary.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Add an optional title for \(node.name)")
                    .accessibilityLabel("Add title for \(node.name)")
                }
            }

            // Synonym summary
            if !node.synonyms.isEmpty {
                Button {
                    activePopover = .synonyms(node.id)
                } label: {
                    Text("\(node.synonyms.count) syn")
                        .font(.caption2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.secondary.opacity(0.15), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(node.synonyms.joined(separator: ", "))
            }
            if supportsRelatedKeywords, !node.relatedKeywords.isEmpty {
                Button {
                    activePopover = .relatedKeywords(node.id)
                } label: {
                    Text("\(node.relatedKeywords.count) #")
                        .font(.caption2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.secondary.opacity(0.15), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(node.relatedKeywords.joined(separator: ", "))
            }

            Spacer()

            if isFocused {
                rowActions(node)
            }
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .background(
            isDropTarget
                ? Color.accentColor.opacity(0.24)
                : (isFocused ? Color.accentColor.opacity(0.18) : Color.clear),
            in: RoundedRectangle(cornerRadius: 4)
        )
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(Color.accentColor, lineWidth: 1.5)
            }
        }
        .onTapGesture {
            if let activeRenameID = renamingID, activeRenameID != item.id {
                if let renamedNode = findNode(id: activeRenameID, in: root) {
                    cancelRename(renamedNode)
                } else {
                    renamingID = nil
                }
                renameFieldFocused = false
            }
            focusedID = item.id
        }
        .modifier(ConditionalNodeDraggable(
            enabled: !isRenaming,
            payload: item.id.uuidString,
            label: node.name.isEmpty ? Self.emptyNamePlaceholder : node.name,
            systemImage: node.isContainer ? "folder" : "tag"
        ))
        .dropDestination(for: String.self) { items, _ in
            handleDrop(items, into: node)
        } isTargeted: { targeted in
            if targeted {
                dropTargetNodeID = item.id
            } else if dropTargetNodeID == item.id {
                dropTargetNodeID = nil
            }
        }
        .modifier(RowPopoverModifier(
            popover: rowPopover,
            node: node,
            onDismiss: { activePopover = nil },
            onMutated: { markMutated(structureChanged: false) }
        ))
        .contextMenu {
            rowMenu(for: node)
        }
    }

    @ViewBuilder
    private func rowActions(_ node: EditableStructuredKeyword) -> some View {
        Menu {
            rowMenu(for: node)
        } label: {
            Image(systemName: "ellipsis.circle")
                .foregroundStyle(.secondary)
                .font(.caption)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Row actions")
        .accessibilityLabel("Actions for \(node.name)")
    }

    @ViewBuilder
    private func rowMenu(for node: EditableStructuredKeyword) -> some View {
        Button("Rename") { startRename(node) }
        if supportsTitles, !node.isContainer {
            Button(node.title == nil ? String(localized: "Set Title…") : String(localized: "Edit Title…")) {
                activePopover = .title(node.id)
            }
        }
        Button("Add Synonym…") { activePopover = .synonyms(node.id) }
        if supportsRelatedKeywords {
            Button("Add Related Keyword…") { activePopover = .relatedKeywords(node.id) }
        }
        Divider()
        Button(addChildLeafTitle) { addChild(under: node, kind: .keyword) }
        Button("Add Child Category") { addChild(under: node, kind: .container) }
        Button("Add Sibling Below") { addSibling(below: node) }
        Divider()
        Button("Indent (make child of previous sibling)") { indent(node) }
            .disabled(!canIndent(node))
        Button("Outdent (move out of parent)") { outdent(node) }
            .disabled(!canOutdent(node))
        Button("Move Up") { moveUp(node) }
            .disabled(!canMoveUp(node))
        Button("Move Down") { moveDown(node) }
            .disabled(!canMoveDown(node))
        Button("Move to Category…") { presentMoveSheet(for: node) }
        Divider()
        Button(node.isContainer ? convertToLeafTitle : String(localized: "Convert to Category")) {
            let becomingContainer = node.isKeyword
            node.kind = becomingContainer ? .container : .keyword
            if becomingContainer {
                node.title = nil
            }
            markMutated()
        }
        Divider()
        Button("Delete", role: .destructive) { delete(node) }
    }

    // MARK: - Visible-row flattening & cache

    private func rebuildRowCache(recountKeywords: Bool = false) {
        var rows: [EditorVisibleRow] = []
        if isSearching {
            let needle = Self.normalizedSearch(trimmedSearch)
            for child in root.children {
                appendFilteredRows(child, depth: 0, needle: needle, ancestorMatched: false, into: &rows)
            }
        } else {
            for child in root.children {
                appendRows(child, depth: 0, into: &rows)
            }
        }
        cachedVisibleRows = rows
        if recountKeywords {
            cachedKeywordCount = countKeywords(in: root)
        }
    }

    private func appendRows(
        _ node: EditableStructuredKeyword,
        depth: Int,
        into rows: inout [EditorVisibleRow]
    ) {
        let hasChildren = node.hasChildren
        let isExpanded = hasChildren && expandedIDs.contains(node.id)
        rows.append(EditorVisibleRow(
            id: node.id,
            node: node,
            depth: depth,
            hasChildren: hasChildren,
            isExpanded: isExpanded
        ))
        if isExpanded {
            for child in node.children {
                appendRows(child, depth: depth + 1, into: &rows)
            }
        }
    }

    @discardableResult
    private func appendFilteredRows(
        _ node: EditableStructuredKeyword,
        depth: Int,
        needle: String,
        ancestorMatched: Bool,
        into rows: inout [EditorVisibleRow]
    ) -> Bool {
        let selfMatches = ancestorMatched || nodeMatchesSearch(node, needle: needle)
        var childRows: [EditorVisibleRow] = []
        var anyChildMatched = false
        for child in node.children {
            if appendFilteredRows(
                child,
                depth: depth + 1,
                needle: needle,
                ancestorMatched: selfMatches && node.isContainer,
                into: &childRows
            ) {
                anyChildMatched = true
            }
        }
        guard selfMatches || anyChildMatched else { return false }
        let hasChildren = node.hasChildren
        rows.append(EditorVisibleRow(
            id: node.id,
            node: node,
            depth: depth,
            hasChildren: hasChildren,
            isExpanded: hasChildren && !childRows.isEmpty
        ))
        rows.append(contentsOf: childRows)
        return true
    }

    private func nodeMatchesSearch(_ node: EditableStructuredKeyword, needle: String) -> Bool {
        if Self.normalizedSearch(node.name).contains(needle) { return true }
        if supportsTitles, !node.isContainer, let title = node.title, Self.normalizedSearch(title).contains(needle) { return true }
        if node.synonyms.contains(where: { Self.normalizedSearch($0).contains(needle) }) { return true }
        if supportsRelatedKeywords,
           node.relatedKeywords.contains(where: { Self.normalizedSearch($0).contains(needle) }) {
            return true
        }
        return false
    }

    fileprivate static func normalizedSearch(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "ø", with: "o")
            .replacingOccurrences(of: "æ", with: "ae")
            .replacingOccurrences(of: "œ", with: "oe")
            .replacingOccurrences(of: "ß", with: "ss")
            .replacingOccurrences(of: "đ", with: "d")
            .replacingOccurrences(of: "ð", with: "d")
            .replacingOccurrences(of: "ł", with: "l")
    }

    private func handleSearchSubmit() {
        guard isSearching else { return }
        if cachedVisibleRows.isEmpty && !hasExactSearchMatch {
            quickAddFromSearch()
        } else if let firstLeaf = cachedVisibleRows.first(where: { $0.node.isKeyword }) ?? cachedVisibleRows.first {
            focusedID = firstLeaf.id
            clearSearchAndRevealFocus()
        }
    }

    private func clearSearchAndRevealFocus() {
        searchText = ""
        searchFieldFocused = false
        if let id = focusedID, let node = findNode(id: id, in: root) {
            expandAncestors(of: node)
            scrollRequestID &+= 1
        }
    }

    private func quickAddFromSearch() {
        let trimmed = trimmedSearch
        guard !trimmed.isEmpty else { return }
        if let existing = findNode(matchingNameOrSynonym: trimmed, in: root) {
            searchText = ""
            searchFieldFocused = false
            expandAncestors(of: existing)
            focusedID = existing.id
            scrollRequestID &+= 1
            feedback = String(localized: "\"\(trimmed)\" is already in this list.")
            return
        }
        let added = EditableStructuredKeyword(name: trimmed, kind: .keyword, parent: root)
        root.children.append(added)
        searchText = ""
        searchFieldFocused = false
        renamingID = nil
        focusedID = added.id
        scrollRequestID &+= 1
        markMutated()
        feedback = String(localized: "Added \"\(trimmed)\" — review and Save to commit.")
    }

    private var keywordCount: Int {
        countKeywords(in: root)
    }

    private func countKeywords(in node: EditableStructuredKeyword) -> Int {
        var n = (node !== root && node.isKeyword) ? 1 : 0
        for child in node.children { n += countKeywords(in: child) }
        return n
    }

    // MARK: - Tree edits

    private func markMutated(structureChanged: Bool = true) {
        guard !isLoading else { return }
        if feedback == Self.savedFeedback {
            feedback = nil
        }
        if !hasUnsavedChanges {
            hasUnsavedChanges = true
        }
        if structureChanged {
            rebuildRowCache(recountKeywords: true)
        }
    }

    private func recomputeHasUnsavedChanges() {
        guard let savedText, !isLoading else {
            hasUnsavedChanges = false
            return
        }
        hasUnsavedChanges = (currentText != savedText)
    }

    private func addTopLevel(kind: StructuredKeyword.Kind) {
        let new = EditableStructuredKeyword(name: "", kind: kind, parent: root)
        root.children.append(new)
        focusedID = new.id
        scrollRequestID &+= 1
        markMutated()
        startRename(new)
    }

    private func addChild(under parent: EditableStructuredKeyword, kind: StructuredKeyword.Kind) {
        let new = EditableStructuredKeyword(name: "", kind: kind, parent: parent)
        parent.children.append(new)
        expandedIDs.insert(parent.id)
        focusedID = new.id
        scrollRequestID &+= 1
        markMutated()
        startRename(new)
    }

    private func addSibling(below node: EditableStructuredKeyword) {
        guard let parent = node.parent,
              let idx = parent.children.firstIndex(where: { $0 === node }) else { return }
        let new = EditableStructuredKeyword(name: "", kind: node.kind, parent: parent)
        parent.children.insert(new, at: idx + 1)
        focusedID = new.id
        scrollRequestID &+= 1
        markMutated()
        startRename(new)
    }

    private func canIndent(_ node: EditableStructuredKeyword) -> Bool {
        guard let parent = node.parent,
              let idx = parent.children.firstIndex(where: { $0 === node }),
              idx > 0
        else { return false }
        return true
    }

    private func indent(_ node: EditableStructuredKeyword) {
        guard
            let parent = node.parent,
            let idx = parent.children.firstIndex(where: { $0 === node }),
            idx > 0
        else { return }
        let newParent = parent.children[idx - 1]
        parent.children.remove(at: idx)
        node.parent = newParent
        newParent.children.append(node)
        expandedIDs.insert(newParent.id)
        markMutated()
    }

    private func canOutdent(_ node: EditableStructuredKeyword) -> Bool {
        guard let parent = node.parent, parent !== root else { return false }
        return true
    }

    private func handleDrop(_ items: [String], into targetParent: EditableStructuredKeyword) -> Bool {
        dropTargetNodeID = nil
        isDropTargetRoot = false
        guard let idString = items.first,
              let draggedID = UUID(uuidString: idString),
              let dragged = findNode(id: draggedID, in: root),
              dragged.move(into: targetParent) else {
            return false
        }
        if targetParent !== root {
            expandedIDs.insert(targetParent.id)
        }
        focusedID = dragged.id
        scrollRequestID &+= 1
        markMutated()
        if targetParent === root {
            feedback = String(localized: "Moved “\(dragged.name)” into top level.")
        } else {
            feedback = String(localized: "Moved “\(dragged.name)” into “\(targetParent.name)”.")
        }
        return true
    }

    private func presentMoveSheet(for node: EditableStructuredKeyword) {
        if let activeRenameID = renamingID {
            if activeRenameID != node.id, let renamedNode = findNode(id: activeRenameID, in: root) {
                cancelRename(renamedNode)
            } else {
                renamingID = nil
            }
            renameFieldFocused = false
        }
        // An unnamed leftover row may have been removed by ending its rename.
        guard findNode(id: node.id, in: root) != nil else { return }
        activePopover = nil
        focusedID = node.id
        moveRequest = MoveSheetRequest(id: node.id)
    }

    private func performMove(_ node: EditableStructuredKeyword, to destination: EditableStructuredKeywordMoveDestination) {
        moveRequest = nil
        guard node.move(into: destination.node) else { return }
        expandAncestors(of: node)
        focusedID = node.id
        scrollRequestID &+= 1
        markMutated()
        if destination.isTopLevel {
            feedback = String(localized: "Moved “\(node.name)” to the top level.")
        } else {
            let path = destination.fullPath.joined(separator: " › ")
            feedback = String(localized: "Moved “\(node.name)” to “\(path)”.")
        }
    }

    /// Creates a new top-level category and moves the row into it.
    private func performMove(_ node: EditableStructuredKeyword, intoNewCategoryNamed rawName: String) {
        let name = Self.sanitizedSingleLine(rawName)
        guard !name.isEmpty else { return }
        let category = EditableStructuredKeyword(name: name, kind: .container, parent: root)
        root.children.append(category)
        performMove(node, to: EditableStructuredKeywordMoveDestination(node: category, isTopLevel: false, path: []))
    }

    private func outdent(_ node: EditableStructuredKeyword) {
        guard
            let parent = node.parent,
            parent !== root,
            let grand = parent.parent,
            let parentIdx = grand.children.firstIndex(where: { $0 === parent }),
            let idx = parent.children.firstIndex(where: { $0 === node })
        else { return }
        parent.children.remove(at: idx)
        node.parent = grand
        grand.children.insert(node, at: parentIdx + 1)
        markMutated()
    }

    private func canMoveUp(_ node: EditableStructuredKeyword) -> Bool {
        guard let parent = node.parent,
              let idx = parent.children.firstIndex(where: { $0 === node }),
              idx > 0
        else { return false }
        return true
    }

    private func moveUp(_ node: EditableStructuredKeyword) {
        guard
            let parent = node.parent,
            let idx = parent.children.firstIndex(where: { $0 === node }),
            idx > 0
        else { return }
        parent.children.swapAt(idx, idx - 1)
        markMutated()
    }

    private func canMoveDown(_ node: EditableStructuredKeyword) -> Bool {
        guard let parent = node.parent,
              let idx = parent.children.firstIndex(where: { $0 === node }),
              idx + 1 < parent.children.count
        else { return false }
        return true
    }

    private func moveDown(_ node: EditableStructuredKeyword) {
        guard
            let parent = node.parent,
            let idx = parent.children.firstIndex(where: { $0 === node }),
            idx + 1 < parent.children.count
        else { return }
        parent.children.swapAt(idx, idx + 1)
        markMutated()
    }

    private func delete(_ node: EditableStructuredKeyword) {
        guard
            let parent = node.parent,
            let idx = parent.children.firstIndex(where: { $0 === node })
        else { return }
        if let activeRenameID = renamingID, findNode(id: activeRenameID, in: node) != nil {
            renamingID = nil
            renameFieldFocused = false
        }
        if let popoverNodeID = activePopover?.nodeID, findNode(id: popoverNodeID, in: node) != nil {
            activePopover = nil
        }
        parent.children.remove(at: idx)
        if focusedID == node.id {
            focusedID = parent.children[safe: idx]?.id
                ?? parent.children.last?.id
                ?? (parent !== root ? parent.id : nil)
        }
        markMutated()
    }

    private func toggleExpand(_ node: EditableStructuredKeyword) {
        if expandedIDs.contains(node.id) { expandedIDs.remove(node.id) }
        else { expandedIDs.insert(node.id) }
    }

    private func startRename(_ node: EditableStructuredKeyword) {
        focusedID = node.id
        renamingID = node.id
        renameFieldFocused = true
    }

    /// Exits rename mode on Esc. If the node was never given a name (and has no
    /// children), it's a leftover blank row from an aborted add — remove it
    /// rather than leave an empty keyword in the list.
    private func cancelRename(_ node: EditableStructuredKeyword) {
        renamingID = nil
        if node.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && node.children.isEmpty {
            delete(node)
            recomputeHasUnsavedChanges()
        }
    }

    /// Cancel / Esc. While renaming, Esc only ends the rename (the Cancel button's key
    /// equivalent can win over the text field's exit command). Otherwise unsaved edits
    /// require confirmation before the editor closes.
    private func requestCancel() {
        if let id = renamingID {
            if let node = findNode(id: id, in: root) {
                cancelRename(node)
            } else {
                renamingID = nil
            }
            return
        }
        if hasUnsavedChanges {
            recomputeHasUnsavedChanges()
        }
        if hasUnsavedChanges {
            showingDiscardConfirmation = true
        } else if !isEmbedded {
            dismiss()
        }
    }

    private var currentText: String {
        StructuredKeywordSerializer.serialize(root.snapshotChildren().flatMap { strip($0) })
    }

    // MARK: - Keyboard helpers

    private func moveFocus(by delta: Int) -> KeyPress.Result {
        let rows = cachedVisibleRows
        guard !rows.isEmpty else { return .ignored }
        if let id = focusedID, let idx = rows.firstIndex(where: { $0.id == id }) {
            let next = (idx + delta).clamped(to: 0...(rows.count - 1))
            focusedID = rows[next].id
        } else {
            focusedID = rows[0].id
        }
        renamingID = nil
        scrollRequestID &+= 1
        return .handled
    }

    private func expandOrDescend() -> KeyPress.Result {
        guard let id = focusedID, let node = findNode(id: id, in: root) else { return .ignored }
        if node.hasChildren {
            if !expandedIDs.contains(node.id) {
                expandedIDs.insert(node.id)
            } else if let first = node.children.first {
                focusedID = first.id
                scrollRequestID &+= 1
            }
            return .handled
        }
        return .ignored
    }

    private func collapseOrAscend() -> KeyPress.Result {
        guard let id = focusedID, let node = findNode(id: id, in: root) else { return .ignored }
        if node.hasChildren && expandedIDs.contains(node.id) {
            expandedIDs.remove(node.id)
            return .handled
        }
        if let parent = node.parent, parent !== root {
            focusedID = parent.id
            scrollRequestID &+= 1
            return .handled
        }
        return .ignored
    }

    private func addSiblingViaShortcut() -> KeyPress.Result {
        guard let id = focusedID, let node = findNode(id: id, in: root) else {
            addTopLevel(kind: .keyword)
            return .handled
        }
        addSibling(below: node)
        return .handled
    }

    private func indentFocused() -> KeyPress.Result {
        guard let id = focusedID, let node = findNode(id: id, in: root), canIndent(node) else { return .ignored }
        indent(node)
        return .handled
    }

    private func shiftTabOutdent() -> KeyPress.Result {
        guard let id = focusedID, let node = findNode(id: id, in: root), canOutdent(node) else { return .ignored }
        outdent(node)
        return .handled
    }

    private func deleteFocusedIfRenameEmpty() -> KeyPress.Result {
        guard let id = focusedID, let node = findNode(id: id, in: root) else { return .ignored }
        // Only delete on a bare-Delete press when the row is empty; otherwise
        // Delete is left to the text field.
        if renamingID == node.id, !node.name.isEmpty { return .ignored }
        delete(node)
        return .handled
    }

    private func findNode(id: UUID, in node: EditableStructuredKeyword) -> EditableStructuredKeyword? {
        if node.id == id, node !== root { return node }
        for child in node.children {
            if let hit = findNode(id: id, in: child) { return hit }
        }
        return nil
    }

    private func findNode(matchingNameOrSynonym name: String, in node: EditableStructuredKeyword, includeContainers: Bool = false) -> EditableStructuredKeyword? {
        let needle = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .lowercased()
        guard !needle.isEmpty else { return nil }
        func walk(_ current: EditableStructuredKeyword) -> EditableStructuredKeyword? {
            if current !== root, (includeContainers || current.isKeyword) {
                let canonicalName = current.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    .precomposedStringWithCanonicalMapping
                    .lowercased()
                if canonicalName == needle { return current }
                if current.synonyms.contains(where: {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                        .precomposedStringWithCanonicalMapping
                        .lowercased() == needle
                }) {
                    return current
                }
            }
            for child in current.children {
                if let hit = walk(child) { return hit }
            }
            return nil
        }
        return walk(node)
    }

    /// The keyword named `name` (case and Unicode normalization ignored) whose ancestors are
    /// exactly `path`.
    private func findNode(named name: String, under path: [String]) -> EditableStructuredKeyword? {
        func key(_ raw: String) -> String {
            raw.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping.lowercased()
        }
        let wantedName = key(name)
        let wantedPath = path.map(key)
        func walk(_ current: EditableStructuredKeyword, ancestors: [String]) -> EditableStructuredKeyword? {
            for child in current.children {
                if child.isKeyword, key(child.name) == wantedName, ancestors == wantedPath { return child }
                if let hit = walk(child, ancestors: ancestors + [key(child.name)]) { return hit }
            }
            return nil
        }
        return walk(root, ancestors: [])
    }

    private func expandAncestors(of node: EditableStructuredKeyword) {
        var current = node.parent
        while let ancestor = current, ancestor !== root {
            expandedIDs.insert(ancestor.id)
            current = ancestor.parent
        }
    }

    private func applyPendingNavigationRequestIfReady() {
        guard !isLoading, let request = navigationRequest else { return }
        onConsumeNavigationRequest?()
        searchText = ""
        searchFieldFocused = false
        switch request.action {
        case .show(let name), .showEntry(let name, _):
            var match: EditableStructuredKeyword?
            if case .showEntry(_, let path) = request.action {
                match = findNode(named: name, under: path)
            }
            if let match = match ?? findNode(matchingNameOrSynonym: name, in: root) {
                expandAncestors(of: match)
                renamingID = nil
                focusedID = match.id
                scrollRequestID &+= 1
            } else {
                feedback = String(localized: "\"\(name)\" was not found in this list.")
            }
        case .add(let name):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if let existing = findNode(matchingNameOrSynonym: trimmed, in: root) {
                expandAncestors(of: existing)
                renamingID = nil
                focusedID = existing.id
                scrollRequestID &+= 1
                feedback = String(localized: "\"\(trimmed)\" is already in this list.")
            } else {
                let added = EditableStructuredKeyword(name: trimmed, kind: .keyword, parent: root)
                root.children.append(added)
                renamingID = nil
                focusedID = added.id
                scrollRequestID &+= 1
                markMutated()
                feedback = String(localized: "Added \"\(trimmed)\" — review and Save to commit.")
            }
        }
    }

    // MARK: - Load / Save / Import / Export

    private func load() {
        let previousFocused = focusedID.flatMap { findNode(id: $0, in: root) }
        let previousFocusedName = previousFocused?.name
        let previousWasContainer = previousFocused?.isContainer ?? false
        renamingID = nil
        renameFieldFocused = false
        activePopover = nil
        // The picker holds rows of the tree being replaced.
        moveRequest = nil
        let parsed = initialTree ?? service.roots
        root = EditableStructuredKeyword.root(from: parsed)
        // Expand the first level by default so the user immediately sees structure.
        expandedIDs = Set(root.children.filter(\.hasChildren).map(\.id))
        if let previousFocusedName,
           let preserved = findNode(
            matchingNameOrSynonym: previousFocusedName,
            in: root,
            includeContainers: previousWasContainer
           ) {
            expandAncestors(of: preserved)
            focusedID = preserved.id
        } else {
            focusedID = root.children.first?.id
        }
        savedText = currentText
        hasUnsavedChanges = false
        baselineText = initialTree == nil ? service.loadedText : nil
        rebuildRowCache(recountKeywords: true)
    }

    private func save(overwriting: Bool = false) {
        // Drop empty-name nodes before serialising (lifting any valid children). This is
        // forgiving — the user can't accidentally lose real nodes or produce literal "[]".
        let cleaned = root.snapshotChildren().flatMap { strip($0) }
        guard !isSaving else { return }
        isSaving = true
        let expectedText = overwriting ? nil : baselineText
        saveTask = Task {
            defer { isSaving = false }
            do {
                let saved: Bool
                if let saveHandler { saved = try await saveHandler(cleaned) }
                else { saved = try await service.saveTree(cleaned, expectedText: expectedText) }
                if saved, !Task.isCancelled {
                    if isEmbedded {
                        let serialized = StructuredKeywordSerializer.serialize(cleaned)
                        savedText = serialized
                        hasUnsavedChanges = false
                        baselineText = initialTree == nil ? service.loadedText : nil
                        feedback = Self.savedFeedback
                    } else {
                        dismiss()
                    }
                }
            } catch is KeywordListBaselineConflictError {
                guard !Task.isCancelled else { return }
                showingSaveConflict = true
            } catch {
                guard !Task.isCancelled else { return }
                feedback = String(localized: "Save failed: \(error.localizedDescription)")
            }
        }
    }

    private static func sanitizedSingleLine(_ value: String) -> String {
        value.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func strip(_ node: StructuredKeyword) -> [StructuredKeyword] {
        let name = Self.sanitizedSingleLine(node.name)
        let cleanedChildren = node.children.flatMap { strip($0) }
        if name.isEmpty { return cleanedChildren }
        return [StructuredKeyword(
            id: node.id,
            name: name,
            kind: node.kind,
            title: node.isKeyword ? StructuredKeyword.sanitizedTitle(node.title) : nil,
            synonyms: node.synonyms.map(Self.sanitizedSingleLine).filter { !$0.isEmpty },
            relatedKeywords: node.relatedKeywords.map(Self.sanitizedSingleLine).filter { !$0.isEmpty },
            children: cleanedChildren
        )]
    }

    private func importFromFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.plainText]
        panel.message = supportsTitles
            ? String(localized: "Choose a Person Names file (.txt)")
            : String(localized: "Choose a PhotoMechanic structured keywords file (.txt)")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        importTask?.cancel()
        let requestID = UUID()
        importRequestID = requestID
        feedback = String(localized: "Importing \(url.lastPathComponent)…")
        importTask = Task {
            do {
                let result = try await TextFileImportService.shared.loadText(
                    from: url,
                    requestID: requestID
                )
                guard importRequestID == requestID else { return }
                importTask = nil
                importRequestID = nil

                switch result {
                case .loaded(let snapshot):
                    let parsed = StructuredKeywordParser.parseString(snapshot.text)
                    renamingID = nil
                    renameFieldFocused = false
                    activePopover = nil
                    moveRequest = nil
                    root = EditableStructuredKeyword.root(from: parsed)
                    expandedIDs = Set(root.children.filter(\.hasChildren).map(\.id))
                    focusedID = root.children.first?.id
                    rebuildRowCache(recountKeywords: true)
                    recomputeHasUnsavedChanges()
                    feedback = String(localized: "Imported \(parsed.count) top-level entries — review and Save to commit.")
                case .cancelledBeforeRead, .cancelledAfterRead:
                    break
                }
            } catch {
                guard importRequestID == requestID else { return }
                importTask = nil
                importRequestID = nil
                feedback = String(localized: "Import failed: \(error.localizedDescription)")
            }
        }
    }

    private func exportToFile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = exportFilename
        panel.message = supportsTitles ? String(localized: "Export Person Names") : String(localized: "Export the structured tree")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let snapshot = root.snapshotChildren().flatMap { strip($0) }
        let text = StructuredKeywordSerializer.serialize(snapshot)
        exportTask?.cancel()
        let requestID = UUID()
        exportRequestID = requestID
        feedback = String(localized: "Exporting \(url.lastPathComponent)…")
        exportTask = Task {
            do {
                let result = try await TextFileExportService.shared.writeText(
                    text,
                    to: url,
                    requestID: requestID
                )
                guard exportRequestID == requestID else { return }
                exportTask = nil
                exportRequestID = nil
                switch result {
                case .committed:
                    feedback = String(localized: "Exported to \(url.lastPathComponent)")
                case .cancelledBeforeWrite:
                    feedback = String(localized: "Export cancelled")
                }
            } catch {
                guard exportRequestID == requestID else { return }
                exportTask = nil
                exportRequestID = nil
                feedback = String(localized: "Export failed: \(error.localizedDescription)")
            }
        }
    }
    private struct RowPopoverModifier: ViewModifier {
        let popover: RowPopover?
        let node: EditableStructuredKeyword
        let onDismiss: () -> Void
        let onMutated: () -> Void

        func body(content: Content) -> some View {
            content.popover(item: Binding(
                get: { popover },
                set: { if $0 == nil { onDismiss() } }
            )) { active in
                switch active {
                case .title:
                    TitleEditorPopover(node: node, onMutated: onMutated)
                case .synonyms:
                    SynonymEditorPopover(node: node, onMutated: onMutated)
                case .relatedKeywords:
                    RelatedKeywordsEditorPopover(node: node, onMutated: onMutated)
                }
            }
        }
    }
}

// MARK: - Move to Category sheet

/// Searchable list of categories a row can move to, with everything under it.
private struct MoveToCategorySheet: View {
    let rowName: String
    let movesChildren: Bool
    let destinations: [EditableStructuredKeywordMoveDestination]
    let onMove: (EditableStructuredKeywordMoveDestination) -> Void
    let onCreateCategory: (String) -> Void
    let onCancel: () -> Void

    private enum Choice: Hashable {
        case destination(UUID)
        case newCategory
    }

    @State private var query = ""
    @State private var selection: Choice?
    @State private var didCommit = false
    @FocusState private var searchFocused: Bool

    private var trimmedQuery: String {
        query.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Destinations matching the search. Name matches come before matches on the path only;
    /// within each group the tree order is kept.
    private var filteredDestinations: [EditableStructuredKeywordMoveDestination] {
        let needle = StructuredKeywordEditor.normalizedSearch(trimmedQuery)
        guard !needle.isEmpty else { return destinations }
        var exact: [EditableStructuredKeywordMoveDestination] = []
        var prefix: [EditableStructuredKeywordMoveDestination] = []
        var contains: [EditableStructuredKeywordMoveDestination] = []
        var pathOnly: [EditableStructuredKeywordMoveDestination] = []
        for destination in destinations {
            let name = StructuredKeywordEditor.normalizedSearch(destination.isTopLevel ? String(localized: "Top Level") : destination.name)
            if name == needle {
                exact.append(destination)
            } else if name.hasPrefix(needle) {
                prefix.append(destination)
            } else if name.contains(needle) {
                contains.append(destination)
            } else if destination.path.contains(where: { StructuredKeywordEditor.normalizedSearch($0).contains(needle) }) {
                pathOnly.append(destination)
            }
        }
        return exact + prefix + contains + pathOnly
    }

    /// Offered when the search names a category that doesn't exist yet.
    private var newCategoryName: String? {
        let name = trimmedQuery
        guard !name.isEmpty else { return nil }
        let needle = StructuredKeywordEditor.normalizedSearch(name)
        let exists = destinations.contains {
            !$0.isTopLevel && $0.node.isContainer && StructuredKeywordEditor.normalizedSearch($0.name) == needle
        }
        return exists ? nil : name
    }

    private var choices: [Choice] {
        filteredDestinations.map { .destination($0.id) } + (newCategoryName == nil ? [] : [.newCategory])
    }

    var body: some View {
        let filtered = filteredDestinations
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Move “\(rowName)”")
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(movesChildren ? String(localized: "Everything under it moves too.") : String(localized: "Choose where it should go."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Search categories", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit { commit() }
                    .onKeyPress(.downArrow) { moveSelection(by: 1) }
                    .onKeyPress(.upArrow) { moveSelection(by: -1) }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))

            ScrollViewReader { proxy in
                List(selection: $selection) {
                    ForEach(filtered) { destination in
                        destinationRow(destination)
                            .tag(Choice.destination(destination.id))
                            .id(Choice.destination(destination.id))
                    }
                    if let newCategoryName {
                        Label("New top-level category “\(newCategoryName)”", systemImage: "folder.badge.plus")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .tag(Choice.newCategory)
                            .id(Choice.newCategory)
                    }
                }
                .contextMenu(forSelectionType: Choice.self, menu: { _ in }, primaryAction: { picked in
                    if let choice = picked.first {
                        selection = choice
                        commit()
                    }
                })
                .overlay {
                    if choices.isEmpty {
                        Text(destinations.isEmpty ? String(localized: "There are no other categories yet.") : String(localized: "No matching categories"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: selection) { _, newValue in
                    if let newValue { proxy.scrollTo(newValue) }
                }
            }

            HStack {
                Spacer()
                Button("Cancel") { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Move") { commit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selection == nil)
            }
        }
        .padding(16)
        .frame(width: 440, height: 440)
        .onAppear {
            searchFocused = true
            selectFirstIfNeeded()
        }
        .onChange(of: query) { _, _ in selectFirstIfNeeded() }
    }

    @ViewBuilder
    private func destinationRow(_ destination: EditableStructuredKeywordMoveDestination) -> some View {
        if destination.isTopLevel {
            Label("Top Level", systemImage: "arrow.up.to.line")
        } else {
            HStack(spacing: 6) {
                Image(systemName: destination.node.isContainer ? "folder" : "tag")
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(destination.name.isEmpty ? String(localized: "(empty)", comment: "Placeholder shown for a keyword row with no name") : destination.name)
                    .lineLimit(1)
                if !destination.path.isEmpty {
                    Text(destination.path.joined(separator: " › "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                Spacer(minLength: 0)
            }
        }
    }

    /// Keeps a valid selection as the search narrows, so Return always has a target.
    private func selectFirstIfNeeded() {
        let current = choices
        if let selection, current.contains(selection) { return }
        selection = current.first
    }

    private func moveSelection(by delta: Int) -> KeyPress.Result {
        let current = choices
        guard !current.isEmpty else { return .ignored }
        let index = selection.flatMap { current.firstIndex(of: $0) } ?? (delta > 0 ? -1 : current.count)
        selection = current[min(max(index + delta, 0), current.count - 1)]
        return .handled
    }

    private func commit() {
        guard !didCommit, let selection else { return }
        switch selection {
        case .destination(let id):
            guard let destination = destinations.first(where: { $0.id == id }) else { return }
            didCommit = true
            onMove(destination)
        case .newCategory:
            guard let newCategoryName else { return }
            didCommit = true
            onCreateCategory(newCategoryName)
        }
    }
}

// MARK: - Title editor popover

private struct TitleEditorPopover: View {
    @Environment(\.dismiss) private var dismiss
    let node: EditableStructuredKeyword
    var onMutated: () -> Void = {}
    @State private var draftTitle: String = ""
    @State private var isLoaded = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Title for \"\(node.name.isEmpty ? String(localized: "(unnamed)") : node.name)\"")
                .font(.headline)
            Text("Optional role or job title used by {persons:title}, {persons:titleFirst}, and {persons:titleAfter}.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("e.g. statsminister", text: $draftTitle)
                .textFieldStyle(.roundedBorder)
                .focused($fieldFocused)
                .onSubmit {
                    applyDraft()
                    dismiss()
                }
                .onChange(of: draftTitle) { _, _ in
                    guard isLoaded else { return }
                    applyDraft()
                }
            HStack {
                if node.title != nil || !draftTitle.isEmpty {
                    Button("Clear", role: .destructive) {
                        draftTitle = ""
                        applyDraft()
                        dismiss()
                    }
                    .controlSize(.small)
                }
                Spacer()
                Button("Done") {
                    applyDraft()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(width: 280)
        .onAppear {
            draftTitle = node.title ?? ""
            isLoaded = true
            fieldFocused = true
        }
    }

    private func applyDraft() {
        let normalized = StructuredKeyword.sanitizedTitle(draftTitle)
        if node.title != normalized {
            node.title = normalized
            onMutated()
        }
    }
}

// MARK: - Synonym editor popover

private struct SynonymEditorPopover: View {
    let node: EditableStructuredKeyword
    var onMutated: () -> Void = {}
    @State private var newSynonym: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Synonyms for \"\(node.name.isEmpty ? String(localized: "(unnamed)") : node.name)\"")
                .font(.headline)
            Text("Synonyms travel with the parent keyword when added to an image.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 4) {
                TextField("Add synonym", text: $newSynonym, onCommit: addSynonym)
                    .textFieldStyle(.roundedBorder)
                Button("Add", action: addSynonym)
                    .disabled(newSynonym.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if node.synonyms.isEmpty {
                Text("No synonyms yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 8)
            } else {
                List {
                    ForEach(Array(node.synonyms.enumerated()), id: \.offset) { idx, synonym in
                        HStack {
                            Text(synonym)
                            Spacer()
                            Button {
                                guard node.synonyms.indices.contains(idx) else { return }
                                node.synonyms.remove(at: idx)
                                onMutated()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove synonym \(synonym)")
                            .help("Remove synonym \(synonym)")
                        }
                    }
                }
                .listStyle(.plain)
                .frame(minHeight: 100, maxHeight: 200)
            }
        }
        .padding(12)
        .frame(width: 280)
    }

    private func addSynonym() {
        let trimmed = newSynonym.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !node.synonyms.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            node.synonyms.append(trimmed)
            onMutated()
        }
        newSynonym = ""
    }
}

private struct RelatedKeywordsEditorPopover: View {
    let node: EditableStructuredKeyword
    var onMutated: () -> Void = {}
    @State private var newKeyword: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Related keywords for \"\(node.name.isEmpty ? String(localized: "(unnamed)") : node.name)\"")
                .font(.headline)
            Text("These are added to Keywords when this row is picked.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 4) {
                TextField("Add related keyword", text: $newKeyword, onCommit: addKeyword)
                    .textFieldStyle(.roundedBorder)
                Button("Add", action: addKeyword)
                    .disabled(newKeyword.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if node.relatedKeywords.isEmpty {
                Text("No related keywords yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 8)
            } else {
                List {
                    ForEach(Array(node.relatedKeywords.enumerated()), id: \.offset) { idx, keyword in
                        HStack {
                            Text(keyword)
                            Spacer()
                            Button {
                                guard node.relatedKeywords.indices.contains(idx) else { return }
                                node.relatedKeywords.remove(at: idx)
                                onMutated()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove related keyword \(keyword)")
                            .help("Remove related keyword \(keyword)")
                        }
                    }
                }
                .listStyle(.plain)
                .frame(minHeight: 100, maxHeight: 200)
            }
        }
        .padding(12)
        .frame(width: 300)
    }

    private func addKeyword() {
        let trimmed = newKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !node.relatedKeywords.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            node.relatedKeywords.append(trimmed)
            onMutated()
        }
        newKeyword = ""
    }
}

private struct ConditionalNodeDraggable: ViewModifier {
    let enabled: Bool
    let payload: String
    let label: String
    let systemImage: String

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.draggable(payload) {
                Label(label, systemImage: systemImage)
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
            }
        } else {
            content
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
