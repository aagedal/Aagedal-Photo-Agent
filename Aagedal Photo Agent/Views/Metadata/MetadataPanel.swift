import AppKit
import SwiftUI
import UniformTypeIdentifiers
import os

nonisolated private let metadataPanelLog = Logger(subsystem: "com.aagedal.photo-agent", category: "MetadataPanel")

private struct MetadataFieldGuidanceModifier: ViewModifier {
    let field: MetadataFieldID

    func body(content: Content) -> some View {
        let helpText = field.guidance.helpText
        content
            .id(field.rawValue)
            .help(helpText)
            .accessibilityElement(children: .contain)
            .accessibilityHint(helpText)
    }
}

extension View {
    /// Gives each editor surface stable navigation identity and the same guidance for pointer and
    /// assistive access. Apply at the field boundary rather than duplicating help on every control.
    func metadataField(_ field: MetadataFieldID) -> some View {
        modifier(MetadataFieldGuidanceModifier(field: field))
    }
}

/// Registers owned SwiftUI buffers rather than interpreting the shared AppKit field editor's
/// text using a possibly delayed FocusState. Repeatable query inputs never register here.
@MainActor
final class MetadataEditorBufferRegistry {
    enum CaptureResult: Equatable { case unchanged, changed, unavailable }
    private struct Buffer {
        let owner: UUID
        let loadID: UUID?
        let read: () -> String
    }
    private var buffers: [String: Buffer] = [:]
    private var pendingInputs: [String: (owner: UUID, commit: () -> Bool)] = [:]

    /// A chip editor's typed-but-unconfirmed token (no Return or comma yet). Flushing commits it
    /// into the editing model so navigation, Write and workspace changes include it.
    func registerPendingInput(key: String, owner: UUID, commit: @escaping () -> Bool) {
        pendingInputs[key] = (owner, commit)
    }

    func unregisterPendingInput(key: String, owner: UUID) {
        if pendingInputs[key]?.owner == owner { pendingInputs[key] = nil }
    }

    /// Commits every registered pending token. Returns whether any changed the model.
    @discardableResult
    func commitPendingInputs() -> Bool {
        var changed = false
        for entry in pendingInputs.values where entry.commit() { changed = true }
        return changed
    }

    func register(key: String, owner: UUID, loadID: UUID?, read: @escaping () -> String,
                  readModel: (() -> String)? = nil, readSynchronizedModel: (() -> String)? = nil) {
        buffers[key] = Buffer(owner: owner, loadID: loadID, read: {
            if let model = readModel?(), let synchronized = readSynchronizedModel?(), model != synchronized {
                return model
            }
            return read()
        })
    }

    static func mayPublishBuffer(registeredLoadID: UUID?, currentLoadID: UUID?, hasMarkedText: Bool) -> Bool {
        registeredLoadID == currentLoadID && !hasMarkedText
    }

    func unregister(key: String, owner: UUID) {
        if buffers[key]?.owner == owner { buffers[key] = nil }
    }

    func capture(key: String?, loadID: UUID?, hasMarkedText: Bool,
                 metadata: inout IPTCMetadata) -> CaptureResult {
        guard !hasMarkedText else { return .unavailable }
        guard let key, let path = Self.keyPath(for: key) else { return .unchanged }
        guard let buffer = buffers[key], buffer.loadID == loadID else { return .unavailable }
        let text = buffer.read()
        let normalized: String? = text.isEmpty ? nil : text
        guard metadata[keyPath: path] != normalized else { return .unchanged }
        metadata[keyPath: path] = normalized
        return .changed
    }

    /// Whether the focused buffer holds text not yet in `metadata` — or cannot be read safely
    /// (marked text, or a buffer registered for another load). Never mutates `metadata`.
    func hasUncommittedText(key: String?, loadID: UUID?, hasMarkedText: Bool,
                            metadata: IPTCMetadata) -> Bool {
        var scratch = metadata
        return capture(key: key, loadID: loadID, hasMarkedText: hasMarkedText, metadata: &scratch) != .unchanged
    }

    // Match the actual EditableTextField/BufferedTextEditor bindings exactly: preserve whitespace,
    // turn only the empty string into nil, and leave specialized controls to their own editors.
    private static func keyPath(for key: String) -> WritableKeyPath<IPTCMetadata, String?>? {
        switch key {
        case "title": \.title
        case "description": \.description
        case "extendedDescription": \.extendedDescription
        case "copyright": \.copyright
        case "rightsUsageTerms": \.rightsUsageTerms
        case "webStatementOfRights": \.webStatementOfRights
        case "digitalImageGUID": \.digitalImageGUID
        case "imageSupplierImageID": \.imageSupplierImageID
        case "jobId": \.jobId
        case "creatorJobTitle": \.creatorJobTitle
        case "descriptionWriter": \.descriptionWriter
        case "credit": \.credit
        case "source": \.source
        case "city": \.city
        case "sublocation": \.sublocation
        case "provinceState": \.provinceState
        case "country": \.country
        case "event": \.event
        case "instructions": \.instructions
        default: nil
        }
    }
}

private struct MetadataEditorCurrentLoadIDReader: Equatable {
    let viewModel: MetadataViewModel

    func callAsFunction() -> UUID? { viewModel.editorBufferLoadID }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.viewModel === rhs.viewModel
    }
}

private struct MetadataProgrammaticFocusRequest: Equatable {
    let key: String
    let id: UUID
}

private struct MetadataVariableProvenanceBridge {
    let showsOverlay: Bool
    let spans: (String) -> [VariableProvenanceSpan]
    let staleness: (String) -> [UUID: VariableSpanStaleness]
    let onTextChanged: (String, String, String) -> Void
    let onUpdateSpan: (String, UUID) -> Void
    let onDetachSpan: (String, UUID) -> Void
}

private extension EnvironmentValues {
    @Entry var metadataEditorBuffers: MetadataEditorBufferRegistry? = nil
    /// The photos the editor holds; a chip editor's typed token never carries to another photo.
    @Entry var metadataEditorSelection: [URL] = []
    @Entry var metadataEditorBufferLoadID: UUID? = nil
    @Entry var metadataEditorCurrentLoadID: MetadataEditorCurrentLoadIDReader? = nil
    @Entry var metadataProgrammaticFocusRequest: MetadataProgrammaticFocusRequest? = nil
    @Entry var metadataVariableProvenanceBridge: MetadataVariableProvenanceBridge? = nil
    @Entry var metadataBatchValuePicker: MetadataBatchValuePicker? = nil
}

/// Lets a field's "Multiple" badge list the selection's distinct values and apply one to every
/// selected photo. Only present in the batch editor.
struct MetadataBatchValuePicker {
    /// Whether `fieldKey` is a field whose values can be listed and picked (cheap; no scan).
    let supports: (String) -> Bool
    let choices: (String) -> [BatchFieldValueChoice]
    let apply: (String, String?) -> Void
}

struct MetadataPanel: View {
    @Environment(AppCommandRouter.self) private var commandRouter
    @Environment(\.openSettings) private var openSettings
    @Bindable var viewModel: MetadataViewModel
    let browserViewModel: BrowserViewModel
    let settingsViewModel: SettingsViewModel
    var initialFocusedField: MetadataFieldID? = nil
    var focusRequestToken: Int = 0
    var onApplyTemplate: (() -> Void)?
    var onSaveTemplate: (() -> Void)?
    var onPendingStatusChanged: (() -> Void)?
    /// Targeted variant used by commits whose photos are known, so a save re-reads only
    /// those photos' sidecars instead of the whole folder. Falls back to the full refresh.
    var onPendingStatusChangedForURLs: (([URL]) -> Void)?
    /// Captioning always commits drafts to the app sidecar. Embedding remains an explicit action.
    var commitsToHistorySidecarOnly = false
    var captionFlushCoordinator: CaptionWorkspaceFlushCoordinator?
    /// The flush-registration owner Caption addresses (`enqueueFlush(owner:)`); nil keeps a
    /// private owner. Lets Caption flush its own editor, never another window's Review drafts.
    var captionFlushOwnerID: UUID? = nil
    var onFocusedFieldChanged: ((MetadataFieldID?) -> Void)?
    var onAutocompletePresentationChanged: ((Bool) -> Void)?
    var onTabTraversalRequested: ((MetadataFieldID, Bool) -> Void)?
    /// Confirmed people on the current photo, placed by face or jersey number (ordered left-to-right, crop-aware in Caption Workspace).
    var confirmedPeople: [CaptionConfirmedPerson] = []
    /// Names given to this folder's face groups (most-seen first), offered as Person Shown suggestions.
    var faceGroupNames: [String] = []
    /// Person Shown names from the previous photo in the current sequence, shown subtly for quick reuse.
    var previousPhotoPeople: [String] = []
    /// Copies all `previousPhotoPeople` into the current photo's Person Shown.
    var onCopyPreviousPeople: (() -> Void)? = nil

    @State private var activePersonMentionQuery: InlineMentionQuery? = nil
    @State private var isShowingDescriptionVariables = false
    @AppStorage(UserDefaultsKeys.showMetadataVariableProvenance) private var showVariableProvenance = false
    @State private var comparisonConflict: DescriptionConflict?
    @State private var personSuggestionMemo = SuggestionCandidateMemo()
    @State private var keywordSuggestionMemo = SuggestionCandidateMemo()
    @State private var isShowingVariableReference = false
    @State private var variableInsertTarget: VariableInsertTarget = .description
    /// Reference box so per-keystroke caret tracking never invalidates `MetadataPanel.body`.
    @State private var fieldSelections = MetadataFieldSelectionBox<String>()
    @State private var showExtendedDescription = false
    @State private var showingHistoryPopover = false
    @State private var showingC2PAForceWritePopover = false
    @State private var showingSaveConfirmation = false
    @State private var saveConfirmationHideTask: Task<Void, Never>?
    @State private var showingListFilePicker = false
    @State private var listFilePickerTarget: ListFileTarget = .keywords
    @FocusState private var focusedField: String?
    @State private var programmaticFocusRequest: MetadataProgrammaticFocusRequest?
    @State private var programmaticFocusTask: Task<Void, Never>?
    @State private var commitDebounceTask: Task<Void, Never>?
    @State private var historyRestoreTask: Task<Void, Never>?
    @State private var showingRawMetadata = false
    @State private var descriptionAssistantSource: DescriptionAssistantRequest?
    @State private var quickDictation = DescriptionQuickDictation()
    @State private var showingStructuredKeywords = false
    @State private var showingStructuredPersonShown = false
    @State private var showingQuickMissionPeoplePopover = false
    @State private var editingQuickList: QuickListType?
    @State private var privateCaptionFlushOwner = UUID()
    private var captionFlushOwner: UUID { captionFlushOwnerID ?? privateCaptionFlushOwner }
    @State private var editorBuffers = MetadataEditorBufferRegistry()
    @State private var showingCaptionAutocomplete = false
    @State private var captionAutocompleteField: MetadataFieldID?
    @State private var activeAutocompleteSeeds: [CaptionAutocompleteSeed] = []
    @State private var captionAutocompleteRestoreFocusKey: String?
    @State private var lastCaptionEditorFocusKey: String?
    @State private var quickListCreationTask: Task<Void, Never>?
    @State private var quickListCreationRequestID: UUID?

    enum ListFileTarget {
        case keywords
        case personShown
        case copyright
        case creator
        case credit
        case city
        case country
        case event

        var quickListType: QuickListType {
            switch self {
            case .keywords: .keywords
            case .personShown: .personShown
            case .copyright: .copyright
            case .creator: .creator
            case .credit: .credit
            case .city: .city
            case .country: .country
            case .event: .event
            }
        }
    }

    enum VariableInsertTarget {
        case title
        case description
        case extendedDescription
        case creator
        case creatorJobTitle
        case descriptionWriter
        case credit
        case copyright
        case rightsUsageTerms
        case webStatementOfRights
        case digitalImageGUID
        case imageSupplierImageID
        case jobId
        case dateCreated
        case city
        case sublocation
        case provinceState
        case country
        case event
        case instructions
        case source

        var focusKey: String {
            switch self {
            case .title: return "title"
            case .description: return "description"
            case .extendedDescription: return "extendedDescription"
            case .creator: return "creator"
            case .creatorJobTitle: return "creatorJobTitle"
            case .descriptionWriter: return "descriptionWriter"
            case .credit: return "credit"
            case .copyright: return "copyright"
            case .rightsUsageTerms: return "rightsUsageTerms"
            case .webStatementOfRights: return "webStatementOfRights"
            case .digitalImageGUID: return "digitalImageGUID"
            case .imageSupplierImageID: return "imageSupplierImageID"
            case .jobId: return "jobId"
            case .dateCreated: return "dateCreated"
            case .city: return "city"
            case .sublocation: return "sublocation"
            case .provinceState: return "provinceState"
            case .country: return "country"
            case .event: return "event"
            case .instructions: return "instructions"
            case .source: return "source"
            }
        }
    }

    @ViewBuilder
    private var keywordsEditor: some View {
        let approved = settingsViewModel.approvedLists
        let approvedActive = approved.isActive(for: .keywords)
        let approvedMode = approved.mode(for: .keywords)
        let quickList = settingsViewModel.loadKeywordsList()

        let suggestionProvider: ((String) -> [ApprovedListSuggestion])? = {
            if approvedActive {
                return { prefix in approved.suggestions(prefix: prefix, in: .keywords) }
            }
            // No approved list: suggest from the quick list and the structured
            // keyword tree.
            let candidates = keywordSuggestionMemo.merged([
                quickList,
                StructuredKeywordService.shared.allDisambiguatedSearchableNames()
            ], using: Self.mergeSuggestionCandidates)
            guard !candidates.isEmpty else { return nil }
            return { prefix in ApprovedListService.suggestions(prefix: prefix, in: candidates) }
        }()

        // Accepting a structured-tree suggestion applies the same keyword-
        // ancestor + synonym expansion as the picker. Only wired when the
        // approved list is inactive — its suggestions are approved entries,
        // never structured nodes.
        let suggestionExpander: ((String) -> StructuredKeywordActivation?)? = approvedActive
            ? nil
            : { name in StructuredKeywordService.shared.activation(forName: name) }

        let validator: ((String) -> KeywordValidation)? = approvedActive
            ? { value in approved.validate(value, in: .keywords) }
            : nil

        let flagged: Set<String> = {
            guard approvedActive, approvedMode != .suggest else { return [] }
            return Set(viewModel.editingMetadata.keywords.filter { !approved.contains($0, in: .keywords) })
        }()

        KeywordsEditorWithDiff(
            label: String(localized: "Keywords"),
            keywords: loadSafeListBinding(\.keywords),
            differs: viewModel.keywordsDiffer(),
            hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("keywords"),
            partialKeywords: viewModel.isBatchEdit ? viewModel.visibleBatchPartialKeywords : [],
            selectedCount: viewModel.selectedCount,
            onPromotePartial: { keyword in
                viewModel.promotePartialKeyword(keyword)
            },
            onChange: { viewModel.markChanged() },
            onCommit: { commitEdits() },
            showPresetSelectionIndicator: true,
            onAddCurrentToQuickList: {
                addCurrentToQuickList(type: .keywords, values: viewModel.editingMetadata.keywords)
            },
            presetList: quickList,
            onChooseListFile: {
                listFilePickerTarget = .keywords
                showingListFilePicker = true
            },
            focusKey: "keywords",
            focusedField: $focusedField,
            suggestionProvider: suggestionProvider,
            validator: validator,
            suggestionExpander: suggestionExpander,
            flaggedKeywords: flagged,
            hideQuickListMenu: false,
            autoHighlightFirstSuggestion: approvedActive && approvedMode != .suggest,
            onValidationReject: { rejected in
                let count = rejected.count
                let title = count == 1
                    ? String(localized: "1 keyword not added — Not in approved list")
                    : String(localized: "\(count) keywords not added — Not in approved list")
                viewModel.notice = MetadataPanelNotice(
                    title: title,
                    detail: rejected,
                    severity: .warning
                )
            },
            onShowStructuredKeywords: {
                showingStructuredKeywords = true
            },
            onEditQuickList: {
                editingQuickList = .keywords
            },
            chipStructuredActionProvider: { keyword in
                let library = StructuredKeywordLibrary.shared
                let _ = library.version
                let _ = StructuredKeywordService.legacy.version
                let _ = StructuredKeywordService.shared.version
                let needle = InlineMentionService.canonicalKey(keyword)

                var sources: [String] = []
                let editableListID = library.editableListID(containingKeyword: keyword)
                if let editableListID {
                    if editableListID == StructuredKeywordLibraryDocument.legacyID {
                        sources.append(String(localized: "My Keywords"))
                    } else if let list = library.document.lists.first(where: { $0.id == editableListID }) {
                        sources.append(list.name)
                    } else {
                        sources.append(String(localized: "Structured"))
                    }
                } else if StructuredKeywordService.shared.containsNameOrSynonym(keyword) {
                    sources.append(String(localized: "IPTC Media Topics"))
                }
                if settingsViewModel.approvedLists.isActive(for: .keywords),
                   settingsViewModel.approvedLists.contains(keyword, in: .keywords) {
                    sources.append(String(localized: "Approved"))
                }
                if settingsViewModel.loadKeywordsList().contains(where: { InlineMentionService.canonicalKey($0) == needle }) {
                    sources.append(String(localized: "Quick list"))
                }
                let sourceSummary = sources.isEmpty ? String(localized: "Not in lists") : sources.joined(separator: " · ")

                if let listID = editableListID {
                    return MetadataChipStructuredAction(
                        mode: .showInList,
                        titleBadge: nil,
                        sourceSummary: sourceSummary,
                        helpText: String(localized: "Show in Structured Keywords"),
                        accessibilityLabel: String(localized: "Show \(keyword) in Structured Keywords"),
                        perform: {
                            settingsViewModel.requestedDestination = .structuredKeywords(
                                listID: listID,
                                request: StructuredEditorNavigationRequest(action: .show(name: keyword))
                            )
                            openSettings()
                        }
                    )
                } else {
                    return MetadataChipStructuredAction(
                        mode: .addToList,
                        titleBadge: nil,
                        sourceSummary: sourceSummary,
                        helpText: String(localized: "Add to Structured Keywords"),
                        accessibilityLabel: String(localized: "Add \(keyword) to Structured Keywords"),
                        perform: {
                            settingsViewModel.requestedDestination = .structuredKeywords(
                                listID: StructuredKeywordLibraryDocument.legacyID,
                                request: StructuredEditorNavigationRequest(action: .add(name: keyword))
                            )
                            openSettings()
                        }
                    )
                }
            }
        )
        .sheet(isPresented: $showingStructuredKeywords) {
            StructuredKeywordsPicker(
                onAddKeywords: { expanded in
                    addStructuredKeywords(expanded)
                },
                onClose: {
                    showingStructuredKeywords = false
                }
            )
        }
        .sheet(item: $editingQuickList) { type in
            KeywordListEditor(
                title: String(localized: "\(type.displayName) Quick List"),
                storeKey: .quick(type)
            )
        }
    }

    @ViewBuilder
    private var personShownEditor: some View {
        let quickList = settingsViewModel.loadPersonShownList()
        let prioritizedFolderSlots = browserViewModel.prioritizedFolderSlots
        let prioritizedForTypeahead: [(name: String, badge: String?, codes: [String])] = prioritizedFolderSlots.map {
            ($0.person.name, $0.slotBadge, $0.shortcutCodes)
        }
        // Fallback candidates: this folder's face groups, then the quick list, the structured
        // Person Shown tree and Known People.
        let otherCandidates = personSuggestionMemo.merged([
            faceGroupNames,
            quickList,
            StructuredKeywordService.personShown.allSearchableNames(),
            KnownPeopleNameSuggestions.shared.currentNames
        ], using: Self.mergeSuggestionCandidates)
        let existingNormalized = Set(
            viewModel.editingMetadata.personShown.map { ApprovedListService.normalize($0) }
        )
        let hasAnySuggestions = !prioritizedForTypeahead.isEmpty || !otherCandidates.isEmpty
        let suggestionProvider: ((String) -> [ApprovedListSuggestion])? = hasAnySuggestions
            ? { prefix in
                ApprovedListService.prioritizedSuggestions(
                    prefix: prefix,
                    prioritizedWithCodes: prioritizedForTypeahead,
                    other: otherCandidates,
                    excludingNormalized: existingNormalized,
                    limit: 16
                )
            }
            : nil
        let isPriorityExpandedForMention = activePersonMentionQuery?.kind == .person
        let mentionQueryText = activePersonMentionQuery?.query ?? ""

        VStack(alignment: .leading, spacing: 6) {
            if let folderURL = browserViewModel.activeFolderMissionContextOwnerURL ?? browserViewModel.currentFolderURL {
                let missionContext = browserViewModel.activeFolderMissionContext
                let hasHeader = !prioritizedFolderSlots.isEmpty || missionContext != nil
                VStack(alignment: .leading, spacing: isPriorityExpandedForMention ? 6 : 4) {
                    HStack(spacing: 6) {
                        if hasHeader {
                            if let missionContext {
                                Text("Mission priority · \(missionContext.missionTitle)")
                                    .font(isPriorityExpandedForMention ? .caption.weight(.semibold) : .caption2.weight(.medium))
                                    .foregroundStyle(isPriorityExpandedForMention ? Color.accentColor : .secondary)
                                    .lineLimit(1)
                            } else if let event = browserViewModel.activeFolderEvent {
                                Text("Guest list priority · \(event.displayName)")
                                    .font(isPriorityExpandedForMention ? .caption.weight(.semibold) : .caption2.weight(.medium))
                                    .foregroundStyle(isPriorityExpandedForMention ? Color.accentColor : .secondary)
                                    .lineLimit(1)
                            } else {
                                Text("Match roster priority")
                                    .font(isPriorityExpandedForMention ? .caption.weight(.semibold) : .caption2.weight(.medium))
                                    .foregroundStyle(isPriorityExpandedForMention ? Color.accentColor : .secondary)
                                    .lineLimit(1)
                            }
                            if isPriorityExpandedForMention {
                                Text("Type @# or name")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 4)
                        Button {
                            showingQuickMissionPeoplePopover.toggle()
                        } label: {
                            Label(
                                hasHeader ? String(localized: "Edit People") : String(localized: "Folder Priority People…"),
                                systemImage: "person.badge.plus"
                            )
                            .font(hasHeader ? .caption2.weight(.medium) : .caption2)
                            .foregroundStyle(hasHeader ? Color.accentColor : Color.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help(
                            hasHeader
                                ? "Quickly add or remove prioritized people for this folder without leaving this tab"
                                : "Pin prioritized people to this folder for Person Shown and Face Group suggestions"
                        )
                        .popover(isPresented: $showingQuickMissionPeoplePopover, arrowEdge: .bottom) {
                            FolderMissionPeopleQuickEditorPopover(
                                folderURL: folderURL,
                                folderTitleFallback: browserViewModel.currentFolderName ?? folderURL.lastPathComponent,
                                context: missionContext,
                                rosterPeople: FolderPrioritizedPeopleMerger.people(fromRoster: browserViewModel.activeFolderMatchRoster),
                                settingsViewModel: settingsViewModel,
                                onUpdated: { updated in
                                    let activeOwner = (browserViewModel.activeFolderMissionContextOwnerURL ?? browserViewModel.currentFolderURL)?.standardizedFileURL
                                    guard activeOwner == folderURL.standardizedFileURL else { return }
                                    browserViewModel.activeFolderMissionContext = updated
                                }
                            )
                        }
                    }
                    if hasHeader, !prioritizedFolderSlots.isEmpty {
                        let visibleSlots = FolderPrioritizedSlot.visible(prioritizedFolderSlots, limit: isPriorityExpandedForMention ? 24 : 12)
                        MissionFlowChipLayout(spacing: isPriorityExpandedForMention ? 6 : 4) {
                            ForEach(visibleSlots) { slot in
                                let person = slot.person
                                let isAlreadyAdded = existingNormalized.contains(ApprovedListService.normalize(person.name))
                                let isExactCodeMatch = isPriorityExpandedForMention && slot.matchesCodeExactly(mentionQueryText)
                                let isPartialMatch = isPriorityExpandedForMention && !mentionQueryText.isEmpty && slot.matchesQuery(mentionQueryText)
                                let isDimmedForFilter = isPriorityExpandedForMention && !mentionQueryText.isEmpty && !isPartialMatch

                                Button {
                                    if isAlreadyAdded {
                                        applyPickAfterLoad {
                                            let norm = ApprovedListService.normalize(person.name)
                                            let beforeCount = viewModel.editingMetadata.personShown.count
                                            viewModel.editingMetadata.personShown.removeAll {
                                                ApprovedListService.normalize($0) == norm
                                            }
                                            if viewModel.editingMetadata.personShown.count != beforeCount {
                                                viewModel.markChanged()
                                                return true
                                            }
                                            return false
                                        }
                                    } else if let activation = StructuredKeywordService.personShown.activation(forName: person.name) {
                                        addStructuredPeople(activation.values, activation: activation)
                                    } else {
                                        applyPickAfterLoad {
                                            viewModel.appendPersonShown([person.name]) > 0
                                        }
                                    }
                                } label: {
                                    HStack(spacing: isPriorityExpandedForMention ? 5 : 4) {
                                        Text("\(slot.slotNumber)")
                                            .font(.system(isPriorityExpandedForMention ? .caption : .caption2, design: .monospaced).weight(.bold))
                                            .foregroundStyle(
                                                isExactCodeMatch
                                                    ? Color.white
                                                    : (isAlreadyAdded ? Color.secondary : Color.accentColor)
                                            )
                                            .padding(.horizontal, isPriorityExpandedForMention ? 5 : 4)
                                            .padding(.vertical, 1)
                                            .background(
                                                isExactCodeMatch
                                                    ? Color.accentColor
                                                    : (isAlreadyAdded ? Color.secondary.opacity(0.14) : Color.accentColor.opacity(0.18)),
                                                in: RoundedRectangle(cornerRadius: 3)
                                            )
                                        Text(person.name)
                                            .font(isPriorityExpandedForMention ? .callout.weight(.medium) : .caption2.weight(.medium))
                                            .foregroundStyle(isAlreadyAdded ? .secondary : .primary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        if let rosterTag = slot.rosterTag {
                                            Text("@\(rosterTag)")
                                                .font(.system(.caption2, design: .monospaced))
                                                .foregroundStyle(isAlreadyAdded ? Color.secondary.opacity(0.8) : Color.accentColor.opacity(0.85))
                                                .lineLimit(1)
                                        }
                                        if isAlreadyAdded {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 8, weight: .bold))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(.horizontal, isPriorityExpandedForMention ? 7 : 5)
                                    .padding(.vertical, isPriorityExpandedForMention ? 4 : 2)
                                    .background(
                                        isExactCodeMatch
                                            ? Color.accentColor.opacity(0.24)
                                            : (isPartialMatch
                                                ? Color.accentColor.opacity(0.18)
                                                : (isAlreadyAdded ? Color.secondary.opacity(0.08) : Color.accentColor.opacity(0.10))),
                                        in: RoundedRectangle(cornerRadius: isPriorityExpandedForMention ? 6 : 4)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: isPriorityExpandedForMention ? 6 : 4)
                                            .stroke(
                                                isExactCodeMatch
                                                    ? Color.accentColor
                                                    : (isAlreadyAdded ? Color.secondary.opacity(0.22) : Color.accentColor.opacity(0.30)),
                                                lineWidth: isExactCodeMatch ? 1.5 : 1
                                            )
                                    )
                                    .opacity(isDimmedForFilter ? 0.35 : 1.0)
                                }
                                .buttonStyle(.plain)
                                .help(
                                    {
                                        let codes = slot.shortcutCodes.map { "@\($0)" }.joined(separator: ", ")
                                        let action = isAlreadyAdded
                                            ? String(localized: "Click to remove from Person Shown")
                                            : String(localized: "Click to add to Person Shown")
                                        return "\(person.displayLabel) · \(codes) · \(action)"
                                    }()
                                )
                            }
                        }
                        .padding(isPriorityExpandedForMention ? 6 : 0)
                        .background(
                            isPriorityExpandedForMention
                                ? Color.accentColor.opacity(0.06)
                                : Color.clear,
                            in: RoundedRectangle(cornerRadius: 7)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(
                                    isPriorityExpandedForMention ? Color.accentColor.opacity(0.28) : Color.clear,
                                    lineWidth: 1
                                )
                        )
                        .animation(.easeOut(duration: 0.14), value: isPriorityExpandedForMention)
                    }
                }
            }

            KeywordsEditorWithDiff(
                label: String(localized: "Person Shown"),
                keywords: loadSafeListBinding(\.personShown),
                differs: viewModel.personShownDiffer(),
                hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("personShown"),
                partialKeywords: viewModel.isBatchEdit ? viewModel.visibleBatchPartialPersonShown : [],
                selectedCount: viewModel.selectedCount,
                onPromotePartial: { person in
                    viewModel.promotePartialPerson(person)
                },
                placeholder: String(localized: "Add name"),
                onChange: { viewModel.markChanged() },
                onCommit: { commitEdits() },
                showPresetSelectionIndicator: true,
                allowsPresetToggleRemoval: true,
                onAddCurrentToQuickList: {
                    addCurrentToQuickList(type: .personShown, values: viewModel.editingMetadata.personShown)
                },
                presetList: quickList,
                onChooseListFile: {
                    listFilePickerTarget = .personShown
                    showingListFilePicker = true
                },
                focusKey: "personShown",
                focusedField: $focusedField,
                suggestionProvider: suggestionProvider,
                // Names from the structured tree expand to include their alternate
                // spellings, same as the picker. Quick-list and Known People names
                // fall back to the plain name.
                suggestionExpander: { name in
                    StructuredKeywordService.personShown.activation(forName: name)
                },
                onSuggestionExpansionCommit: { activation in
                    guard viewModel.isEditorLoading else {
                        return addStructuredPersonSideKeywords(for: activation)
                    }
                    applyPickAfterLoad { addStructuredPersonSideKeywords(for: activation) }
                    return false
                },
                showSuggestionsWhenEmpty: !prioritizedForTypeahead.isEmpty,
                onShowStructuredKeywords: {
                    showingStructuredPersonShown = true
                },
                structuredPickerHelp: String(localized: "Open Person Names picker"),
                chipStructuredActionProvider: { person in
                    let service = StructuredKeywordService.personShown
                    let _ = service.version
                    let needle = InlineMentionService.canonicalKey(person)
                    let inStructured = service.containsNameOrSynonym(person)

                    var sources: [String] = []
                    if inStructured {
                        sources.append(String(localized: "Person Names"))
                    }
                    if let missionEntry = browserViewModel.prioritizedFolderPeople.first(where: {
                        InlineMentionService.canonicalKey($0.person.name) == needle
                    }) {
                        sources.append(missionEntry.badge)
                    }
                    if faceGroupNames.contains(where: { InlineMentionService.canonicalKey($0) == needle }) {
                        sources.append(String(localized: "Face Groups", comment: "Suggestion source: a name given to a face group in this folder"))
                    }
                    if settingsViewModel.loadPersonShownList().contains(where: { InlineMentionService.canonicalKey($0) == needle }) {
                        sources.append(String(localized: "Quick list"))
                    }
                    if KnownPeopleNameSuggestions.shared.currentNames.contains(where: { InlineMentionService.canonicalKey($0) == needle }) {
                        sources.append(String(localized: "Known People"))
                    }
                    let sourceSummary = sources.isEmpty ? String(localized: "Not in lists") : sources.joined(separator: " · ")

                    if inStructured {
                        return MetadataChipStructuredAction(
                            mode: .showInList,
                            titleBadge: service.title(forName: person),
                            sourceSummary: sourceSummary,
                            helpText: String(localized: "Show in Person Names"),
                            accessibilityLabel: String(localized: "Show \(person) in Person Names"),
                            perform: {
                                settingsViewModel.requestedDestination = .structuredPersonShown(
                                    StructuredEditorNavigationRequest(action: .show(name: person))
                                )
                                openSettings()
                            }
                        )
                    } else {
                        return MetadataChipStructuredAction(
                            mode: .addToList,
                            titleBadge: nil,
                            sourceSummary: sourceSummary,
                            helpText: String(localized: "Add to Person Names"),
                            accessibilityLabel: String(localized: "Add \(person) to Person Names"),
                            perform: {
                                settingsViewModel.requestedDestination = .structuredPersonShown(
                                    StructuredEditorNavigationRequest(action: .add(name: person))
                                )
                                openSettings()
                            }
                        )
                    }
                }
            )

            if !previousPhotoPeople.isEmpty {
                let missingFromCurrent = previousPhotoPeople.filter {
                    !existingNormalized.contains(ApprovedListService.normalize($0))
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Label("Previous photo", systemImage: "arrow.uturn.backward")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Spacer(minLength: 4)
                        if !missingFromCurrent.isEmpty {
                            Button {
                                if let onCopyPreviousPeople {
                                    onCopyPreviousPeople()
                                } else {
                                    applyPickAfterLoad {
                                        viewModel.appendPersonShown(missingFromCurrent) > 0
                                    }
                                }
                            } label: {
                                Text("Copy all (⌃⇧P)")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Add all people from the previous photo to Person Shown without changing other fields")
                        }
                    }
                    MissionFlowChipLayout(spacing: 4) {
                        ForEach(previousPhotoPeople, id: \.self) { name in
                            let alreadyOnPhoto = existingNormalized.contains(ApprovedListService.normalize(name))
                            Button {
                                guard !alreadyOnPhoto else { return }
                                if let activation = StructuredKeywordService.personShown.activation(forName: name) {
                                    addStructuredPeople(activation.values, activation: activation)
                                } else {
                                    applyPickAfterLoad {
                                        viewModel.appendPersonShown([name]) > 0
                                    }
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: alreadyOnPhoto ? "checkmark" : "plus")
                                        .font(.system(size: 8, weight: .semibold))
                                    Text(name)
                                        .font(.caption2)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                                .foregroundStyle(alreadyOnPhoto ? .tertiary : .secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(
                                    Color.secondary.opacity(alreadyOnPhoto ? 0.05 : 0.10),
                                    in: RoundedRectangle(cornerRadius: 4)
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(alreadyOnPhoto)
                            .help(alreadyOnPhoto ? "\(name) is already in Person Shown" : "Add \(name) from the previous photo")
                        }
                    }
                }
                .padding(.top, 2)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("People from previous photo")
            }
        }
        .sheet(isPresented: $showingStructuredPersonShown) {
            StructuredKeywordsPicker(
                onAddKeywords: { expanded in
                    addStructuredPeople(expanded)
                },
                onActivate: { activation in
                    addStructuredPeople(activation.values, activation: activation)
                },
                onClose: {
                    showingStructuredPersonShown = false
                },
                service: .personShown,
                supportsRelatedKeywords: true,
                supportsTitles: true,
                searchPrompt: String(localized: "Search names, titles, or alternate spellings…"),
                emptyTitle: String(localized: "No Person Names file loaded"),
                emptySubtitle: String(localized: "Build or import a name tree in Settings → Person Names.")
            )
        }
    }

    private var organisationShownNameEditor: some View {
        KeywordsEditorWithDiff(
            label: String(localized: "Organisation Shown Name"),
            keywords: $viewModel.editingMetadata.organisationsShownNames,
            differs: viewModel.organisationShownNamesDiffer(),
            hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("organisationShownName"),
            placeholder: String(localized: "Add organisation name"),
            onChange: { viewModel.markChanged() },
            onCommit: { commitEdits() },
            focusKey: "organisationShownName",
            focusedField: $focusedField,
            hideQuickListMenu: true
        )
    }

    private var organisationShownCodeEditor: some View {
        KeywordsEditorWithDiff(
            label: String(localized: "Organisation Shown Code"),
            keywords: $viewModel.editingMetadata.organisationsShownCodes,
            differs: viewModel.organisationShownCodesDiffer(),
            hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("organisationShownCode"),
            placeholder: String(localized: "Add organisation code"),
            onChange: { viewModel.markChanged() },
            onCommit: { commitEdits() },
            focusKey: "organisationShownCode",
            focusedField: $focusedField,
            hideQuickListMenu: true
        )
    }

    private var sceneCodeEditor: some View {
        let suggestions = IPTCSceneCode.all.map(\.displayValue)
        return KeywordsEditorWithDiff(
            label: String(localized: "Scene Code"),
            keywords: $viewModel.editingMetadata.sceneCodes,
            differs: viewModel.sceneCodesDiffer(),
            hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("sceneCode"),
            placeholder: String(localized: "Add 6-digit code or scene name"),
            onChange: { viewModel.markChanged() },
            onCommit: { commitEdits() },
            focusKey: "sceneCode",
            focusedField: $focusedField,
            suggestionProvider: { prefix in
                ApprovedListService.suggestions(prefix: prefix, in: suggestions)
            },
            validator: { value in
                let code = IPTCSceneCode.normalizedEditorValue(value)
                guard IPTCSceneCode.isCurrent(code) else {
                    return .reject(reason: String(localized: "Use a current six-digit IPTC Scene NewsCode."))
                }
                return .acceptCanonical(code)
            },
            flaggedKeywords: Set(viewModel.editingMetadata.sceneCodes.filter {
                !IPTCSceneCode.isCurrent($0)
            }),
            hideQuickListMenu: true,
            autoHighlightFirstSuggestion: true
        )
    }

    private var subjectCodeEditor: some View {
        KeywordsEditorWithDiff(
            label: String(localized: "Subject Code"),
            keywords: $viewModel.editingMetadata.subjectCodes,
            differs: viewModel.subjectCodesDiffer(),
            hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("subjectCode"),
            placeholder: String(localized: "Add deprecated 8-digit Subject Code"),
            onChange: {
                viewModel.markChanged()
                recordBatchControlledMutation(.subjectCode, values: viewModel.editingMetadata.subjectCodes)
            },
            onCommit: { commitEdits() },
            focusKey: MetadataFieldID.subjectCode.rawValue,
            focusedField: $focusedField,
            validator: { value in
                let canonical = IPTCSubjectCode.normalizedValue(value)
                guard IPTCSubjectCode.isCurrentSyntax(canonical) else {
                    return .reject(reason: String(localized: "Use an eight-digit IPTC Subject Code."))
                }
                return .acceptCanonical(canonical)
            },
            flaggedKeywords: Set(viewModel.editingMetadata.subjectCodes.filter {
                !IPTCSubjectCode.isCurrentSyntax($0)
            }),
            hideQuickListMenu: true
        )
    }

    private var mediaTopicEditor: some View {
        let binding = Binding<[String]>(
            get: { viewModel.editingMetadata.mediaTopics.map(\.editorValue) },
            set: { values in
                let existing = Dictionary(
                    viewModel.editingMetadata.mediaTopics.map { ($0.termIdentifier, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                viewModel.editingMetadata.mediaTopics = IPTCControlledVocabularyTerm.normalizedValues(
                    values.compactMap { value in
                        if let retained = existing[value] { return retained }
                        guard let parsed = IPTCControlledVocabularyTerm.mediaTopic(metadataValue: value) else {
                            return nil
                        }
                        return existing[parsed.termIdentifier] ?? parsed
                    }
                )
            }
        )
        return KeywordsEditorWithDiff(
            label: String(localized: "Media Topic"),
            keywords: binding,
            differs: viewModel.mediaTopicsDiffer(),
            hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("mediaTopic"),
            placeholder: String(localized: "Add 8-digit Media Topic NewsCode"),
            onChange: {
                viewModel.markChanged()
                recordBatchControlledMutation(
                    .mediaTopic,
                    values: viewModel.editingMetadata.mediaTopics.map(\.termIdentifier)
                )
            },
            onCommit: { commitEdits() },
            focusKey: MetadataFieldID.mediaTopic.rawValue,
            focusedField: $focusedField,
            validator: { value in
                guard let canonical = IPTCControlledVocabularyTerm.mediaTopic(metadataValue: value) else {
                    return .reject(reason: String(localized: "Use an eight-digit IPTC Media Topic NewsCode or canonical URI."))
                }
                return .acceptCanonical(canonical.editorValue)
            },
            flaggedKeywords: Set(viewModel.editingMetadata.mediaTopics.compactMap {
                $0.isMediaTopic ? nil : $0.termIdentifier
            }),
            hideQuickListMenu: true
        )
    }

    private var genreEditor: some View {
        let binding = Binding<[String]>(
            get: { viewModel.editingMetadata.genres.map { $0.genreCode ?? $0.termIdentifier } },
            set: { values in
                let existing = Dictionary(
                    viewModel.editingMetadata.genres.map { ($0.termIdentifier, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                viewModel.editingMetadata.genres = IPTCControlledVocabularyTerm.normalizedValues(
                    values.compactMap { value in
                        if let retained = existing[value] { return retained }
                        guard let parsed = IPTCControlledVocabularyTerm.genre(metadataValue: value) else {
                            return nil
                        }
                        let known = IPTCGenreCode.entry(for: value)
                        var labeled = parsed
                        labeled.name = existing[parsed.termIdentifier]?.name ?? known?.name
                        return existing[parsed.termIdentifier] ?? labeled
                    }
                )
            }
        )
        let suggestions = IPTCGenreCode.all.map(\.displayValue)
        return KeywordsEditorWithDiff(
            label: String(localized: "Genre"),
            keywords: binding,
            differs: viewModel.genresDiffer(),
            hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("genre"),
            placeholder: String(localized: "Choose an IPTC Genre NewsCode"),
            onChange: {
                viewModel.markChanged()
                recordBatchControlledMutation(
                    .genre,
                    values: viewModel.editingMetadata.genres.map(\.termIdentifier)
                )
            },
            onCommit: { commitEdits() },
            focusKey: MetadataFieldID.genre.rawValue,
            focusedField: $focusedField,
            suggestionProvider: { prefix in
                ApprovedListService.suggestions(prefix: prefix, in: suggestions)
            },
            validator: { value in
                guard let code = IPTCGenreCode.normalizedEditorValue(value) else {
                    return .reject(reason: String(localized: "Choose a current IPTC Genre NewsCode."))
                }
                return .acceptCanonical(code)
            },
            flaggedKeywords: Set(viewModel.editingMetadata.genres.compactMap {
                guard let code = $0.genreCode else { return $0.termIdentifier }
                return IPTCGenreCode.entry(for: code) == nil ? code : nil
            }),
            hideQuickListMenu: true,
            autoHighlightFirstSuggestion: true
        )
    }

    private func recordBatchControlledMutation(_ field: MetadataFieldID, values: [String]) {
        guard viewModel.isBatchEdit else { return }
        try? viewModel.setBatchMutation(
            values.isEmpty ? .clear : .overwrite(.repeatable(values)),
            for: field
        )
    }

    /// Merges suggestion sources into one candidate list, deduplicated
    /// case-insensitively. First occurrence wins, so earlier sources control
    /// the casing shown in the suggestions popover.
    private static func mergeSuggestionCandidates(_ sources: [String]...) -> [String] {
        mergeSuggestionCandidates(sources)
    }

    private static func mergeSuggestionCandidates(_ sources: [[String]]) -> [String] {
        var seen = Set<String>()
        var merged: [String] = []
        for source in sources {
            for entry in source {
                let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if seen.insert(trimmed.lowercased()).inserted {
                    merged.append(trimmed)
                }
            }
        }
        return merged
    }

    /// Fields where free-text suggestions are safe. Controlled vocabularies, dates, and unique
    /// identifiers keep their dedicated editors and are intentionally excluded.
    private static let captionAutocompleteFields: Set<MetadataFieldID> = [
        .headline, .description, .extendedDescription,
        .keywords, .personShown, .organisationShownName, .organisationShownCode,
        .creatorJobTitle, .descriptionWriter, .credit, .copyright,
        .rightsUsageTerms, .webStatementOfRights, .jobId,
        .city, .sublocation, .provinceState, .country, .event, .instructions, .source,
    ]

    private var focusedCaptionAutocompleteField: MetadataFieldID? {
        guard captionFlushCoordinator != nil,
              let focusedField,
              let field = MetadataFieldID(rawValue: focusedField),
              Self.captionAutocompleteFields.contains(field) else {
            return nil
        }
        return field
    }

    @discardableResult
    private func openCaptionAutocomplete() -> Bool {
        guard let key = focusedField,
              let field = focusedCaptionAutocompleteField else { return false }
        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
           editor.hasMarkedText() {
            showAutocompleteNotice(String(localized: "Finish the active text composition before opening suggestions."))
            return true
        }

        // Capture and flush the exact field before focus moves into the popover. Clearing the
        // FocusState prevents the popover's search field from being mistaken for a caption editor.
        flushBufferedFields()
        captionAutocompleteField = field
        activeAutocompleteSeeds = captionAutocompleteSeeds(for: field)
        captionAutocompleteRestoreFocusKey = key
        focusedField = nil
        showingCaptionAutocomplete = true
        return true
    }

    private func closeCaptionAutocomplete() {
        showingCaptionAutocomplete = false
        activeAutocompleteSeeds = []
    }

    private func restoreCaptionAutocompleteFocus() {
        let key = captionAutocompleteRestoreFocusKey
        captionAutocompleteField = nil
        captionAutocompleteRestoreFocusKey = nil
        guard let key else { return }
        DispatchQueue.main.async {
            focusedField = key
        }
    }

    private func applyCaptionAutocompleteSuggestion(_ suggestion: CaptionAutocompleteSuggestion) {
        guard let field = captionAutocompleteField else { return }
        let composition: CaptionAutocompleteCompositionState
        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
           editor.hasMarkedText() {
            composition = .active
        } else {
            composition = .committed
        }

        var insertionSuggestion = suggestion
        if field == .keywords {
            let source: KeywordSource = suggestion.provenances.contains(.structuredKeywords)
                ? .structuredTree
                : .user
            let validated = settingsViewModel.approvedLists.validateBulk(
                suggestion.insertionValues,
                in: .keywords,
                source: source
            )
            if !validated.rejected.isEmpty {
                viewModel.notice = MetadataPanelNotice(
                    title: String(localized: "Suggestion not inserted — Not in approved list"),
                    detail: validated.rejected,
                    severity: .warning
                )
                return
            }
            insertionSuggestion = CaptionAutocompleteSuggestion(
                field: suggestion.field,
                displayValue: suggestion.displayValue,
                insertionValues: validated.accepted,
                provenances: suggestion.provenances,
                matchKind: suggestion.matchKind
            )
        }

        switch CaptionAutocompleteService.apply(
            insertionSuggestion,
            to: field,
            metadata: viewModel.editingMetadata,
            compositionState: composition
        ) {
        case let .applied(updated):
            let previousMetadata = viewModel.editingMetadata
            viewModel.editingMetadata = updated
            if !viewModel.isBatchEdit {
                for key in MetadataVariableProvenance.trackedFieldKeys {
                    let oldText = MetadataVariableProvenance.fieldText(for: key, in: previousMetadata)
                    let newText = MetadataVariableProvenance.fieldText(for: key, in: updated)
                    if oldText != newText {
                        viewModel.applyTrackedTextChange(fieldKey: key, oldText: oldText, newText: newText)
                    }
                }
            }
            viewModel.markChanged()
            commitEdits()
            closeCaptionAutocomplete()
        case .refused(.activeComposition):
            showAutocompleteNotice(String(localized: "Finish the active text composition before inserting a suggestion."))
        case .refused(.fieldMismatch):
            showAutocompleteNotice(String(localized: "The focused metadata field changed. Reopen suggestions for the intended field."))
        case .refused(.emptyInsertion), .refused(.noChange):
            closeCaptionAutocomplete()
        }
    }

    private func showAutocompleteNotice(_ message: String) {
        viewModel.notice = MetadataPanelNotice(
            title: String(localized: "Suggestion not inserted"),
            detail: [message],
            severity: .warning
        )
    }

    private func captionAutocompleteSeeds(for field: MetadataFieldID) -> [CaptionAutocompleteSeed] {
        var seeds: [CaptionAutocompleteSeed] = []

        if field == .keywords, settingsViewModel.approvedLists.isActive(for: .keywords) {
            seeds += settingsViewModel.approvedLists.allEntries(for: .keywords).map {
                CaptionAutocompleteSeed(field: field, displayValue: $0, provenance: .approvedList)
            }
        }

        if field == .keywords {
            seeds += StructuredKeywordService.shared.allDisambiguatedSearchableNames().map { name in
                let insertion = StructuredKeywordService.shared.activation(forName: name)?.values ?? [name]
                return CaptionAutocompleteSeed(
                    field: field,
                    displayValue: name,
                    insertionValues: insertion,
                    provenance: .structuredKeywords
                )
            }
        } else if field == .personShown {
            seeds += browserViewModel.prioritizedFolderPeople.map { entry in
                CaptionAutocompleteSeed(
                    field: field,
                    displayValue: entry.person.name,
                    insertionValues: [entry.person.name],
                    provenance: .plannedMission
                )
            }
            seeds += faceGroupNames.map {
                CaptionAutocompleteSeed(field: field, displayValue: $0, provenance: .faceGroups)
            }
            seeds += StructuredKeywordService.personShown.allSearchableNames().map { name in
                let insertion = StructuredKeywordService.personShown.activation(forName: name)?.values ?? [name]
                return CaptionAutocompleteSeed(
                    field: field,
                    displayValue: name,
                    insertionValues: insertion,
                    provenance: .structuredPersonShown
                )
            }
            seeds += KnownPeopleNameSuggestions.shared.currentNames
                .sorted { CaptionAutocompleteService.normalized($0) < CaptionAutocompleteService.normalized($1) }
                .map { CaptionAutocompleteSeed(field: field, displayValue: $0, provenance: .knownPeople) }
        }

        seeds += CaptionAutocompleteService.currentFolderSeeds(
            from: browserViewModel.images.compactMap(\.metadata),
            fields: [field]
        )

        if let quickList = quickListType(for: field) {
            seeds += settingsViewModel.entries(for: quickList).map {
                CaptionAutocompleteSeed(
                    field: field,
                    displayValue: $0,
                    provenance: .utf8TextList(name: "\(quickList.displayName) list")
                )
            }
        }
        return seeds
    }

    private func quickListType(for field: MetadataFieldID) -> QuickListType? {
        switch field {
        case .keywords: return .keywords
        case .personShown: return .personShown
        case .copyright: return .copyright
        case .creator: return .creator
        case .credit: return .credit
        case .city: return .city
        case .country: return .country
        case .event: return .event
        default: return nil
        }
    }

    private func inlineMentionSuggestions(
        kind: InlineMentionTriggerKind,
        query: String
    ) -> InlineMentionLookupResult {
        var candidates: [InlineMentionCandidate] = []
        var order = 0
        let missingListKindIfEmpty: InlineMentionMissingListKind?

        switch kind {
        case .person:
            let uniqueFaceNames = CaptionConfirmedPersonFormatter.uniqueLeftToRightNames(from: confirmedPeople)
            if !uniqueFaceNames.isEmpty {
                let numberedNames = Set(confirmedPeople.filter(\.isLocatedByNumber).map(\.name))
                for (index, name) in uniqueFaceNames.enumerated() {
                    let faceIndex = index + 1
                    candidates.append(InlineMentionCandidate(
                        kind: .person,
                        canonicalValue: name,
                        shortcutCodes: ["f\(faceIndex)"],
                        slotBadge: "F\(faceIndex)",
                        sourcePriority: 0,
                        sourceLabel: numberedNames.contains(name)
                            ? String(localized: "Number · L→R", comment: "Mention source: jersey number, ordered left to right")
                            : String(localized: "Face · L→R", comment: "Mention source: face, ordered left to right"),
                        originalOrder: order
                    ))
                    order += 1
                }
                if let leftToRightText = CaptionConfirmedPersonFormatter.format(
                    people: confirmedPeople,
                    includeDirectionPrefix: true
                ) {
                    candidates.append(InlineMentionCandidate(
                        kind: .person,
                        canonicalValue: leftToRightText,
                        shortcutCodes: ["lr"],
                        slotBadge: "L→R",
                        metadataPersonNames: uniqueFaceNames,
                        isCodeTriggeredOnly: true,
                        sourcePriority: 0,
                        sourceLabel: uniqueFaceNames.count == 1
                            ? String(localized: "1 person")
                            : String(localized: "\(uniqueFaceNames.count) people"),
                        originalOrder: order
                    ))
                    order += 1
                }
            }
            for name in viewModel.editingMetadata.personShown {
                candidates.append(InlineMentionCandidate(
                    kind: .person,
                    canonicalValue: name,
                    sourcePriority: 1,
                    sourceLabel: String(localized: "In photo"),
                    originalOrder: order
                ))
                order += 1
            }
            if let everyone = InlineMentionService.everyoneInPhotoCandidate(
                faceNames: uniqueFaceNames,
                personShown: viewModel.editingMetadata.personShown,
                originalOrder: order
            ) {
                candidates.append(everyone)
                order += 1
            }
            for slot in browserViewModel.prioritizedFolderSlots {
                candidates.append(InlineMentionCandidate(
                    kind: .person,
                    canonicalValue: slot.person.name,
                    shortcutCodes: slot.shortcutCodes,
                    slotBadge: slot.slotBadge,
                    sourcePriority: 2,
                    sourceLabel: slot.badge.isEmpty ? String(localized: "Mission") : slot.badge,
                    originalOrder: order
                ))
                order += 1
            }
            for name in faceGroupNames {
                candidates.append(InlineMentionCandidate(
                    kind: .person,
                    canonicalValue: name,
                    sourcePriority: 3,
                    sourceLabel: String(localized: "Face Groups", comment: "Suggestion source: a name given to a face group in this folder"),
                    originalOrder: order
                ))
                order += 1
            }
            let personService = StructuredKeywordService.personShown
            for node in personService.allMentionNodes() {
                candidates.append(InlineMentionCandidate(
                    kind: .person,
                    canonicalValue: node.name,
                    title: node.title,
                    synonyms: node.synonyms,
                    contextPath: node.treePath,
                    expansionValues: node.expansionValues,
                    relatedKeywords: node.relatedKeywords,
                    categoryKeywords: node.categoryKeywords,
                    sourcePriority: 4,
                    sourceLabel: String(localized: "Person Names"),
                    originalOrder: order
                ))
                order += 1
            }
            for name in settingsViewModel.loadPersonShownList() {
                candidates.append(InlineMentionCandidate(
                    kind: .person,
                    canonicalValue: name,
                    sourcePriority: 5,
                    sourceLabel: String(localized: "Quick list"),
                    originalOrder: order
                ))
                order += 1
            }
            for name in KnownPeopleNameSuggestions.shared.currentNames {
                candidates.append(InlineMentionCandidate(
                    kind: .person,
                    canonicalValue: name,
                    sourcePriority: 6,
                    sourceLabel: String(localized: "Known People"),
                    originalOrder: order
                ))
                order += 1
            }
            missingListKindIfEmpty = personService.isLoading ? nil : .personNames

        case .keyword:
            let approved = settingsViewModel.approvedLists
            let approvedActive = approved.isActive(for: .keywords)
            let approvedStrict = approvedActive && approved.mode(for: .keywords) == .strict
            let allowStructuredBypass = approved.allowStructuredBypass(.keywords)
            let keywordService = StructuredKeywordService.shared

            if approvedActive {
                for entry in approved.allEntries(for: .keywords) {
                    candidates.append(InlineMentionCandidate(
                        kind: .keyword,
                        canonicalValue: entry,
                        sourcePriority: 0,
                        sourceLabel: String(localized: "Approved"),
                        originalOrder: order
                    ))
                    order += 1
                }
            }
            if !approvedStrict || allowStructuredBypass {
                for node in keywordService.allMentionNodes() {
                    candidates.append(InlineMentionCandidate(
                        kind: .keyword,
                        canonicalValue: node.name,
                        synonyms: node.synonyms,
                        contextPath: node.treePath,
                        expansionValues: node.expansionValues,
                        sourcePriority: node.isIPTC ? 2 : 1,
                        sourceLabel: node.isIPTC ? "IPTC" : (node.listLabel ?? String(localized: "Structured")),
                        originalOrder: order
                    ))
                    order += 1
                }
            }
            if !approvedStrict {
                for entry in settingsViewModel.loadKeywordsList() {
                    candidates.append(InlineMentionCandidate(
                        kind: .keyword,
                        canonicalValue: entry,
                        sourcePriority: 3,
                        sourceLabel: String(localized: "Quick list"),
                        originalOrder: order
                    ))
                    order += 1
                }
                var seenFolderKeywords = Set<String>()
                for keyword in viewModel.editingMetadata.keywords {
                    let key = InlineMentionService.canonicalKey(keyword)
                    if !key.isEmpty, seenFolderKeywords.insert(key).inserted {
                        candidates.append(InlineMentionCandidate(
                            kind: .keyword,
                            canonicalValue: keyword,
                            sourcePriority: 4,
                            sourceLabel: String(localized: "In photo"),
                            originalOrder: order
                        ))
                        order += 1
                    }
                }
                for image in browserViewModel.images {
                    for keyword in image.keywords {
                        let key = InlineMentionService.canonicalKey(keyword)
                        if !key.isEmpty, seenFolderKeywords.insert(key).inserted {
                            candidates.append(InlineMentionCandidate(
                                kind: .keyword,
                                canonicalValue: keyword,
                                sourcePriority: 4,
                                sourceLabel: String(localized: "Folder"),
                                originalOrder: order
                            ))
                            order += 1
                        }
                    }
                }
            }
            if approvedStrict && !allowStructuredBypass {
                missingListKindIfEmpty = .approvedKeywords
            } else {
                missingListKindIfEmpty = keywordService.isLoading ? nil : .keywords
            }
        }

        let memoryScores = InlineMentionMemoryStore.shared.scores(for: kind, query: query)
        return InlineMentionService.lookup(
            kind: kind,
            query: query,
            candidates: candidates,
            memoryScores: memoryScores,
            missingListKindIfEmpty: missingListKindIfEmpty
        )
    }

    private func openSettingsForMissingInlineMentionList(_ missingKind: InlineMentionMissingListKind) {
        switch missingKind {
        case .personNames:
            settingsViewModel.requestedDestination = .structuredPersonShown(nil)
        case .keywords:
            settingsViewModel.requestedDestination = .structuredKeywords(listID: nil, request: nil)
        case .approvedKeywords:
            settingsViewModel.requestedDestination = .approvedKeywords
        }
        openSettings()
    }

    private func handleInlineMentionAccepted(
        _ match: InlineMentionMatch,
        action: InlineMentionConfirmAction,
        typedQuery: String
    ) {
        if !typedQuery.isEmpty && !match.matchedByCode {
            InlineMentionMemoryStore.shared.recordSelection(
                kind: match.kind,
                query: typedQuery,
                canonicalValue: match.memoryKey
            )
        }
        guard match.addsToMetadata(for: action) else { return }

        switch match.kind {
        case .person:
            if let multiNames = match.metadataPersonNames, !multiNames.isEmpty {
                var allValues: [String] = []
                var activations: [StructuredKeywordActivation] = []
                for name in multiNames {
                    if let activation = StructuredKeywordService.personShown.activation(forName: name) {
                        allValues.append(contentsOf: activation.values)
                        activations.append(activation)
                    } else {
                        allValues.append(name)
                    }
                }
                _ = viewModel.appendPersonShown(allValues)
                for activation in activations {
                    _ = addStructuredPersonSideKeywords(for: activation)
                }
                return
            }
            let values: [String]
            let sideActivation: StructuredKeywordActivation?
            if let expansionValues = match.expansionValues, !expansionValues.isEmpty {
                values = expansionValues
                sideActivation = StructuredKeywordActivation(
                    values: expansionValues,
                    relatedKeywords: match.relatedKeywords,
                    categoryKeywords: match.categoryKeywords
                )
            } else {
                let fallback = StructuredKeywordService.personShown.activation(forName: match.canonicalValue)
                values = fallback?.values ?? [match.canonicalValue]
                sideActivation = fallback
            }
            _ = viewModel.appendPersonShown(values)
            if let sideActivation {
                _ = addStructuredPersonSideKeywords(for: sideActivation)
            }
        case .keyword:
            let approved = settingsViewModel.approvedLists
            let approvedActive = approved.isActive(for: .keywords)
            let approvedStrict = approvedActive && approved.mode(for: .keywords) == .strict
            let allowStructured = !approvedStrict || approved.allowStructuredBypass(.keywords)

            let values: [String]
            let source: KeywordSource
            if let expansionValues = match.expansionValues, !expansionValues.isEmpty {
                values = expansionValues
                source = .structuredTree
            } else if allowStructured,
                      let fallback = StructuredKeywordService.shared.activation(forName: match.canonicalValue) {
                values = fallback.values
                source = .structuredTree
            } else {
                values = [match.canonicalValue]
                source = .user
            }
            let validated = ApprovedListService.shared.validateBulk(values, in: .keywords, source: source)
            if !validated.rejected.isEmpty {
                let count = validated.rejected.count
                let title = count == 1
                    ? String(localized: "1 keyword not added — Not in approved list")
                    : String(localized: "\(count) keywords not added — Not in approved list")
                viewModel.notice = MetadataPanelNotice(
                    title: title,
                    detail: validated.rejected,
                    severity: .warning
                )
            }
            if !validated.accepted.isEmpty {
                _ = viewModel.appendKeywords(validated.accepted)
            }
        }
    }

    private func addStructuredKeywords(_ expanded: [String]) {
        // Routes through approved-list validation with `.structuredTree` source
        // so the "Always allow keywords from structured list" toggle can short-
        // circuit when on (the default). When the toggle is off, structured
        // keywords get validated against the approved list like any other source.
        let validated = ApprovedListService.shared.validateBulk(expanded, in: .keywords, source: .structuredTree)
        if !validated.rejected.isEmpty {
            let count = validated.rejected.count
            let title = count == 1
                ? String(localized: "1 keyword not added — Not in approved list")
                : String(localized: "\(count) keywords not added — Not in approved list")
            viewModel.notice = MetadataPanelNotice(
                title: title,
                detail: validated.rejected,
                severity: .warning
            )
        }
        let accepted = validated.accepted
        applyPickAfterLoad { viewModel.appendKeywords(accepted) > 0 }
    }

    /// Applies a keyword/person pick and commits it — after the current load when the editor
    /// is still loading, since the placeholder editor can't be saved and the load replaces it.
    private func applyPickAfterLoad(_ pick: @escaping @MainActor () -> Bool) {
        viewModel.performAfterEditorLoad(commit: { commitEdits() }, pick)
    }

    /// Keyword/Person Shown editor binding that holds additions made while the editor is
    /// loading until that load completes (see `applyPickAfterLoad`).
    private func loadSafeListBinding(_ keyPath: WritableKeyPath<IPTCMetadata, [String]>) -> Binding<[String]> {
        Binding(
            get: { viewModel.editingMetadata[keyPath: keyPath] },
            set: { newValue in
                let current = viewModel.editingMetadata[keyPath: keyPath]
                let added = newValue.filter { !current.contains($0) }
                guard viewModel.isShowingLoadPlaceholder, !added.isEmpty else {
                    viewModel.editingMetadata[keyPath: keyPath] = newValue
                    return
                }
                applyPickAfterLoad {
                    let count = keyPath == \IPTCMetadata.keywords
                        ? viewModel.appendKeywords(added)
                        : viewModel.appendPersonShown(added)
                    return count > 0
                }
            }
        )
    }

    /// Adds names picked from the structured Person Shown tree. Person Shown has
    /// no approved list, so names are appended directly; related `#keyword`
    /// entries are routed through the approved-keyword validation path.
    private func addStructuredPeople(_ expanded: [String], activation: StructuredKeywordActivation? = nil) {
        applyPickAfterLoad {
            let addedPeople = viewModel.appendPersonShown(expanded)
            let addedSideKeywords = activation.map(addStructuredPersonSideKeywords(for:)) ?? false
            return addedPeople > 0 || addedSideKeywords
        }
    }

    @discardableResult
    private func addStructuredPersonSideKeywords(for activation: StructuredKeywordActivation) -> Bool {
        var incoming = activation.relatedKeywords
        if AppDefaults.store.bool(forKey: UserDefaultsKeys.structuredPersonShownCategoriesAsKeywords) {
            incoming = activation.categoryKeywords + incoming
        }
        guard !incoming.isEmpty else { return false }
        let validated = ApprovedListService.shared.validateBulk(incoming, in: .keywords, source: .structuredTree)
        let added = viewModel.appendKeywords(validated.accepted)
        if !validated.rejected.isEmpty {
            let count = validated.rejected.count
            let title = count == 1
                ? String(localized: "1 related keyword not added — Not in approved list")
                : String(localized: "\(count) related keywords not added — Not in approved list")
            viewModel.notice = MetadataPanelNotice(
                title: title,
                detail: validated.rejected,
                severity: .warning
            )
        }
        return added > 0
    }

    private func addCurrentToQuickList(type: QuickListType, values: [String]) {
        let sanitized = sanitizeQuickListValues(values)
        guard !sanitized.isEmpty else { return }
        appendToQuickList(type: type, values: sanitized)
    }

    private func addCurrentToQuickList(type: QuickListType, value: String?) {
        addCurrentToQuickList(type: type, values: [value].compactMap { $0 })
    }

    private func sanitizeQuickListValues(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for value in values {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            guard !seen.contains(trimmed) else { continue }
            seen.insert(trimmed)
            result.append(trimmed)
        }
        return result
    }

    private func appendToQuickList(type: QuickListType, values: [String]) {
        cancelQuickListCreation()
        let requestID = UUID()
        quickListCreationRequestID = requestID
        quickListCreationTask = Task {
            do {
                let destinationURL = try await KeywordListsStore.shared.resolveURL(for: .quick(type))
                guard quickListCreationRequestID == requestID, !Task.isCancelled else { return }
                // Quick lists always live in the managed store, so the first addition simply
                // creates the managed file — once the storage route (iCloud or local) is settled.
                let result = try await KeywordListEditorPersistenceService.shared.appendEntries(
                    values,
                    to: destinationURL,
                    createDestinationIfMissing: KeywordListsStore.shared.isSettledRoute(destinationURL),
                    requestID: requestID
                )
                completeQuickListMutation(result, type: type, requestID: requestID)
            } catch {
                guard quickListCreationRequestID == requestID else { return }
                quickListCreationTask = nil
                quickListCreationRequestID = nil
                metadataPanelLog.error("Failed to append Quick List: \(error.localizedDescription, privacy: .private)")
                guard !(error is CancellationError) else { return }
                let description = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                viewModel.notice = MetadataPanelNotice(
                    title: String(localized: "Couldn't add to \(type.displayName) Quick List"),
                    detail: [description],
                    severity: .error
                )
            }
        }
    }

    private func completeQuickListMutation(
        _ result: QuickListMutationResult,
        type: QuickListType,
        requestID: UUID
    ) {
        if case let .committed(commit) = result {
            // Publish every durable commit before checking whether this view still owns the
            // request. A disappearing or superseded panel must not leave observers stale.
            KeywordListsStore.shared.recordExternalWrite(
                to: .quick(type),
                destinationURL: commit.destinationURL,
                entries: commit.entries,
                sourceID: commit.requestID
            )
        }
        guard quickListCreationRequestID == requestID else { return }
        quickListCreationTask = nil
        quickListCreationRequestID = nil
        if case .missingDestination = result {
            viewModel.notice = MetadataPanelNotice(
                title: String(localized: "Quick List not updated yet"),
                detail: [String(localized: "Keyword list storage (iCloud Drive) isn't ready. Try again in a moment.")],
                severity: .warning)
        }
    }

    private func cancelQuickListCreation() {
        quickListCreationRequestID = nil
        quickListCreationTask?.cancel()
        quickListCreationTask = nil
    }

    private func insertVariable(_ variable: String) {
        applyInsertion(variable, to: variableInsertTarget)
    }

    private func openVariableReference(for target: VariableInsertTarget, compact: Bool = false) {
        variableInsertTarget = target
        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
            fieldSelections[target.focusKey] = editor.selectedRange()
        }
        if compact { isShowingDescriptionVariables = true }
        else { isShowingVariableReference = true }
    }

    private func openVariableReferenceFromShortcut() {
        let target = targetForFocusKey(focusedField) ?? variableInsertTarget
        openVariableReference(for: target)
    }

    private func targetForFocusKey(_ key: String?) -> VariableInsertTarget? {
        switch key {
        case "title": return .title
        case "description": return .description
        case "extendedDescription": return .extendedDescription
        case "creator": return .creator
        case "creatorJobTitle": return .creatorJobTitle
        case "descriptionWriter": return .descriptionWriter
        case "credit": return .credit
        case "copyright": return .copyright
        case "rightsUsageTerms": return .rightsUsageTerms
        case "webStatementOfRights": return .webStatementOfRights
        case "digitalImageGUID": return .digitalImageGUID
        case "imageSupplierImageID": return .imageSupplierImageID
        case "jobId": return .jobId
        case "dateCreated": return .dateCreated
        case "city": return .city
        case "sublocation": return .sublocation
        case "provinceState": return .provinceState
        case "country": return .country
        case "event": return .event
        case "instructions": return .instructions
        case "source": return .source
        default: return nil
        }
    }

    private func applyInsertion(_ insertion: String, to target: VariableInsertTarget) {
        flushBufferedFields()
        let current = fieldValue(for: target)
        if focusedField == target.focusKey,
           let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
           editor.string == current {
            fieldSelections[target.focusKey] = editor.selectedRange()
        }
        let selection = selectionForTarget(target, text: current)
        let (updated, newSelection) = insertText(insertion, into: current, selection: selection)
        setFieldValue(updated, for: target)
        if !viewModel.isBatchEdit {
            viewModel.applyTrackedTextEdit(
                fieldKey: target.focusKey,
                oldText: current,
                range: selection,
                replacement: insertion,
                newText: updated
            )
        }
        fieldSelections[target.focusKey] = newSelection
        let targetKey = target.focusKey
        DispatchQueue.main.async {
            guard focusedField == targetKey,
                  let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
                  editor.string == updated else { return }
            let maxLen = (editor.string as NSString).length
            editor.selectedRange = clampedSelection(newSelection, maxLength: maxLen)
        }
        viewModel.markChanged()
    }

    /// The description's mic: the first click opens the popover and starts recording, the
    /// next one stops and inserts the text.
    private func toggleDescriptionDictation() {
        if quickDictation.isRecording {
            quickDictation.stop()
            quickDictation.isPopoverShown = false
            return
        }
        guard !quickDictation.isTranscribing, flushBufferedFields(),
              let imageURL = viewModel.selectedURLs.first else { return }
        let current = viewModel.editingMetadata.description ?? ""
        // The cursor, when the description is being edited; otherwise append.
        var insertionRange: NSRange?
        if focusedField == VariableInsertTarget.description.focusKey,
           let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
           editor.string == current {
            insertionRange = editor.selectedRange()
        }
        let source = DescriptionTranscriptionSource(
            imageURL: imageURL, editorLoadID: viewModel.editorBufferLoadID,
            originalDescription: current, insertionRange: insertionRange)
        quickDictation.begin(source) { text, source in
            insertDictatedDescription(text, source: source)
        }
    }

    /// Puts dictated text into the description: at the cursor the description had when the mic
    /// was clicked (if the text has not changed since), else at the end, with a space between it
    /// and the neighbouring words.
    private func insertDictatedDescription(_ dictated: String, source: DescriptionTranscriptionSource) -> Bool {
        guard flushBufferedFields(), !viewModel.isLoading, !viewModel.isBatchEdit,
              viewModel.selectedURLs.count == 1,
              viewModel.selectedURLs.first?.standardizedFileURL == source.imageURL.standardizedFileURL,
              viewModel.editorBufferLoadID == source.editorLoadID else { return false }
        let target = VariableInsertTarget.description
        let current = fieldValue(for: target)
        let length = current.utf16.count
        let requested = current == source.originalDescription ? source.insertionRange : nil
        let selection = clampedSelection(requested ?? NSRange(location: length, length: 0), maxLength: length)
        let insertion = DictationInsertion.spaced(dictated, into: current, at: selection)
        let (updated, newSelection) = insertText(insertion, into: current, selection: selection)
        viewModel.applyTrackedTextEdit(fieldKey: target.focusKey, oldText: current, range: selection,
                                       replacement: insertion, newText: updated)
        setFieldValue(updated, for: target)
        fieldSelections[target.focusKey] = newSelection
        viewModel.markChanged()
        commitEdits()
        let key = target.focusKey
        DispatchQueue.main.async {
            guard focusedField == key,
                  let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
                  editor.string == updated else { return }
            editor.selectedRange = clampedSelection(newSelection, maxLength: (editor.string as NSString).length)
        }
        return true
    }

    private func fieldValue(for target: VariableInsertTarget) -> String {
        switch target {
        case .title: return viewModel.editingMetadata.title ?? ""
        case .description: return viewModel.editingMetadata.description ?? ""
        case .extendedDescription: return viewModel.editingMetadata.extendedDescription ?? ""
        case .creator: return IPTCMetadata.creatorEditorValue(viewModel.editingMetadata.creators)
        case .creatorJobTitle: return viewModel.editingMetadata.creatorJobTitle ?? ""
        case .descriptionWriter: return viewModel.editingMetadata.descriptionWriter ?? ""
        case .credit: return viewModel.editingMetadata.credit ?? ""
        case .copyright: return viewModel.editingMetadata.copyright ?? ""
        case .rightsUsageTerms: return viewModel.editingMetadata.rightsUsageTerms ?? ""
        case .webStatementOfRights: return viewModel.editingMetadata.webStatementOfRights ?? ""
        case .digitalImageGUID: return viewModel.editingMetadata.digitalImageGUID ?? ""
        case .imageSupplierImageID: return viewModel.editingMetadata.imageSupplierImageID ?? ""
        case .jobId: return viewModel.editingMetadata.jobId ?? ""
        case .dateCreated: return viewModel.editingMetadata.dateCreated ?? ""
        case .city: return viewModel.editingMetadata.city ?? ""
        case .sublocation: return viewModel.editingMetadata.sublocation ?? ""
        case .provinceState: return viewModel.editingMetadata.provinceState ?? ""
        case .country: return viewModel.editingMetadata.country ?? ""
        case .event: return viewModel.editingMetadata.event ?? ""
        case .instructions: return viewModel.editingMetadata.instructions ?? ""
        case .source: return viewModel.editingMetadata.source ?? ""
        }
    }

    private func setFieldValue(_ value: String, for target: VariableInsertTarget) {
        let normalized: String? = value.isEmpty ? nil : value
        switch target {
        case .title: viewModel.editingMetadata.title = normalized
        case .description: viewModel.editingMetadata.description = normalized
        case .extendedDescription: viewModel.editingMetadata.extendedDescription = normalized
        case .creator: viewModel.editingMetadata.creators = IPTCMetadata.creators(fromEditorValue: value)
        case .creatorJobTitle: viewModel.editingMetadata.creatorJobTitle = normalized
        case .descriptionWriter: viewModel.editingMetadata.descriptionWriter = normalized
        case .credit: viewModel.editingMetadata.credit = normalized
        case .copyright: viewModel.editingMetadata.copyright = normalized
        case .rightsUsageTerms: viewModel.editingMetadata.rightsUsageTerms = normalized
        case .webStatementOfRights: viewModel.editingMetadata.webStatementOfRights = normalized
        case .digitalImageGUID: viewModel.editingMetadata.digitalImageGUID = normalized
        case .imageSupplierImageID: viewModel.editingMetadata.imageSupplierImageID = normalized
        case .jobId: viewModel.editingMetadata.jobId = normalized
        case .dateCreated: viewModel.editingMetadata.dateCreated = normalized
        case .city: viewModel.editingMetadata.city = normalized
        case .sublocation: viewModel.editingMetadata.sublocation = normalized
        case .provinceState: viewModel.editingMetadata.provinceState = normalized
        case .country: viewModel.editingMetadata.country = normalized
        case .event: viewModel.editingMetadata.event = normalized
        case .instructions: viewModel.editingMetadata.instructions = normalized
        case .source: viewModel.editingMetadata.source = normalized
        }
    }

    private func selectionForTarget(_ target: VariableInsertTarget, text: String) -> NSRange {
        let maxLength = text.utf16.count
        let selection = fieldSelections[target.focusKey] ?? NSRange(location: maxLength, length: 0)
        return clampedSelection(selection, maxLength: maxLength)
    }

    private func clampedSelection(_ selection: NSRange, maxLength: Int) -> NSRange {
        let location = min(maxLength, max(0, selection.location))
        let length = min(maxLength - location, max(0, selection.length))
        return NSRange(location: location, length: length)
    }

    private func insertText(_ insertion: String, into current: String, selection: NSRange) -> (String, NSRange) {
        guard let range = Range(selection, in: current) else {
            let updated = current + insertion
            return (updated, NSRange(location: updated.utf16.count, length: 0))
        }
        let updated = current.replacingCharacters(in: range, with: insertion)
        let newLocation = selection.location + insertion.utf16.count
        return (updated, NSRange(location: newLocation, length: 0))
    }

    /// Synchronously copies only a registered scalar/multiline buffer belonging to this load.
    @discardableResult
    private func flushBufferedFields(includingPendingTokens: Bool = false) -> Bool {
        guard !viewModel.isLoading else { return false }
        let marked = (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true
        // A keyword or name typed without Return/comma is part of the edit at navigation, Write,
        // workspace and quit boundaries (field focus loss commits it in the chip editor itself).
        // Ordinary saves leave it alone, so a rejected token does not re-flash on every save.
        if includingPendingTokens, !marked { editorBuffers.commitPendingInputs() }
        let previousMetadata = viewModel.editingMetadata
        var updated = previousMetadata
        let result = editorBuffers.capture(key: focusedField, loadID: viewModel.editorBufferLoadID,
            hasMarkedText: marked, metadata: &updated)
        if result == .changed {
            viewModel.editingMetadata = updated
            if !viewModel.isBatchEdit {
                for key in MetadataVariableProvenance.trackedFieldKeys {
                    let oldText = MetadataVariableProvenance.fieldText(for: key, in: previousMetadata)
                    let newText = MetadataVariableProvenance.fieldText(for: key, in: updated)
                    if oldText != newText,
                       let fieldProv = viewModel.variableProvenance?.fieldProvenance(for: key),
                       fieldProv.lastResolvedText != newText {
                        viewModel.applyTrackedTextChange(fieldKey: key, oldText: oldText, newText: newText)
                    }
                }
            }
            viewModel.markChanged()
        }
        return result != .unavailable
    }

    /// While loading: whether the editor holds anything the user typed or changed for this load
    /// (model edits, picks queued for the load, an uncommitted field buffer, or marked text).
    /// Only then must a flush refuse.
    private func hasEditsDuringLoad() -> Bool {
        if viewModel.hasUnpersistedEditorChanges || viewModel.hasDeferredEditorActions { return true }
        let marked = (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true
        return editorBuffers.hasUncommittedText(key: focusedField, loadID: viewModel.editorBufferLoadID,
            hasMarkedText: marked, metadata: viewModel.editingMetadata)
    }

    /// The shared field editor is reused by AppKit, so spell/grammar state must be reset on every
    /// focus change. Names, identifiers, codes, and controlled vocabulary fields deliberately do
    /// not receive prose corrections.
    private func configureSystemWritingAssistance(for focusKey: String?) {
        let proseFields: Set<MetadataFieldID> = [.headline, .description, .extendedDescription, .rightsUsageTerms]
        let enabled = focusKey.flatMap(MetadataFieldID.init(rawValue:)).map(proseFields.contains)
            ?? false
        DispatchQueue.main.async {
            guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView else { return }
            editor.isContinuousSpellCheckingEnabled = enabled
            editor.isGrammarCheckingEnabled = enabled
        }
    }

    private static func captionSaveFailureMessage(for urls: [URL], cause: String) -> String {
        guard urls.count == 1 else {
            return String(localized: "Couldn't save the caption for the selected photos. \(cause)")
        }
        return String(localized: "Couldn't save the caption for \(urls[0].lastPathComponent). \(cause)")
    }

    private func commitEdits() {
        commitDebounceTask?.cancel()
        flushBufferedFields()
        // The placeholder editor shown during a load has no verified XMP baseline and is
        // replaced by the load; picks made meanwhile commit via `applyPickAfterLoad`.
        guard !viewModel.isShowingLoadPlaceholder else { return }
        // A pending draft loaded from disk is not a new edit. Moving focus (including to
        // voice-memo playback) must not automatically rewrite that draft or its XMP mirror.
        guard viewModel.hasUnpersistedEditorChanges else { return }
        // Unresolved placeholders are owned by Process Variables. An ordinary focus-loss save
        // can otherwise write the literals and make that variable request conflict with the
        // "newer" metadata produced by its own editor.
        guard !viewModel.shouldDeferAutomaticCommitForVariables else { return }
        if let captionFlushCoordinator {
            do {
                // Field blur and debounce must capture the same immutable FIFO request as
                // navigation. A failed mirror then retries that event instead of inventing it again.
                try captionFlushCoordinator.enqueueFlush(owner: captionFlushOwner)
            } catch {
                viewModel.saveError = Self.captionSaveFailureMessage(
                    for: viewModel.selectedURLs, cause: error.localizedDescription)
            }
            return
        }
        if commitsToHistorySidecarOnly {
            let savedURLs = viewModel.selectedURLs
            viewModel.saveToSidecar()
            notifyPendingStatusChanged(for: savedURLs)
            return
        }
        // A delayed focus-loss save can fire after the browser moved on. The selection-change
        // boundary already saved the editor's photos then; saving again here would use the
        // new selection's write mode for them.
        let editorURLs = viewModel.selectedURLs
        guard Set(browserViewModel.selectedImages.map(\.url)) == Set(editorURLs) else { return }
        // The mode follows the photos the editor holds. Simple resolves C2PA to .writeToFile
        // and deliberately ignores content credentials — no warning, the file is written like
        // any other.
        let mode = viewModel.editorWriteMode(knownC2PAURLs: browserViewModel.c2paURLs(among: editorURLs))
        viewModel.commitEdits(
            mode: mode,
            onComplete: { notifyPendingStatusChanged(for: editorURLs) }
        )
    }

    /// Tab in a multi-line editor moves focus like it does in single-line fields. Caption
    /// supplies its own keyboard order; elsewhere follow the window's key view loop, and fall
    /// back to stepping through the panel's visible text fields if that loop is not wired.
    private func tabTraversal(from field: MetadataFieldID) -> (Bool) -> Void {
        if let onTabTraversalRequested {
            return { reverse in onTabTraversalRequested(field, reverse) }
        }
        return { reverse in moveFocusAlongKeyViewLoop(from: field, reverse: reverse) }
    }

    private func moveFocusAlongKeyViewLoop(from field: MetadataFieldID, reverse: Bool) {
        guard let window = NSApp.keyWindow, let editor = window.firstResponder as? NSView else { return }
        if reverse { window.selectKeyView(preceding: editor) } else { window.selectKeyView(following: editor) }
        guard window.firstResponder === editor else { return }
        let order = settingsViewModel.visibleIPTCMetadataFieldsInOrder.map(\.rawValue).filter { key in
            MetadataEditorFieldPaths.scalarText(for: key) != nil
                && key != "dateCreated" && key != "countryCode"
                && (key != MetadataFieldID.extendedDescription.rawValue || showExtendedDescription)
        }
        guard let index = order.firstIndex(of: field.rawValue), order.count > 1 else { return }
        let next = reverse ? (index - 1 + order.count) % order.count : (index + 1) % order.count
        focusedField = order[next]
    }

    private func notifyPendingStatusChanged(for urls: [URL]) {
        if let onPendingStatusChangedForURLs {
            onPendingStatusChangedForURLs(urls)
        } else {
            onPendingStatusChanged?()
        }
    }

    var body: some View {
        Group {
            if viewModel.selectedCount == 0 {
                Text("No image selected")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    ScrollViewReader { scrollProxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 10) {
                                if viewModel.isBatchEdit {
                                    BatchEditBanner(
                                        count: viewModel.selectedCount,
                                        isLoading: viewModel.isLoadingBatchMetadata
                                    )
                                }

                                noticeBanner
                                ratingAndLabelSection
                                actionButtons
                                Divider()
                                priorityFieldsSection
                                classificationSection
                                Divider()
                                gpsSection
                                    .id("gps")
                            }
                            .padding()
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if viewModel.isLoading {
                                ProgressView()
                                    .controlSize(.small)
                                    .padding(8)
                            }
                        }
                        .onChange(of: focusedField) { _, newValue in
                            if let field = newValue {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    scrollProxy.scrollTo(field, anchor: .center)
                                }
                            }
                        }
                        .onAppear {
                            if let initialFocusedField {
                                applyProgrammaticFocus(initialFocusedField, scrollProxy: scrollProxy)
                            }
                        }
                        .onChange(of: ProgrammaticFocusTrigger(field: initialFocusedField, token: focusRequestToken)) { _, trigger in
                            if let field = trigger.field {
                                applyProgrammaticFocus(field, scrollProxy: scrollProxy)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("metadata.panel")
        .accessibilityValue(viewModel.variableProcessingStatus ?? "")
        .environment(\.metadataEditorBuffers, editorBuffers)
        .environment(\.metadataVariableProvenanceBridge, viewModel.isBatchEdit ? nil : MetadataVariableProvenanceBridge(
            showsOverlay: showVariableProvenance,
            spans: { fieldKey in viewModel.trackedProvenanceSpans(for: fieldKey) },
            staleness: { fieldKey in viewModel.provenanceStalenessBySpanID(for: fieldKey) },
            onTextChanged: { fieldKey, oldText, newText in
                viewModel.applyTrackedTextChange(fieldKey: fieldKey, oldText: oldText, newText: newText)
            },
            onUpdateSpan: { fieldKey, spanID in
                flushBufferedFields()
                viewModel.reprocessSingleProvenanceSpan(
                    id: spanID,
                    in: fieldKey,
                    commitsImmediately: !commitsToHistorySidecarOnly && captionFlushCoordinator == nil
                ) {
                    notifyPendingStatusChanged(for: viewModel.selectedURLs)
                }
            },
            onDetachSpan: { fieldKey, spanID in
                viewModel.detachProvenanceSpan(id: spanID, in: fieldKey)
            }
        ))
        .environment(\.metadataBatchValuePicker, viewModel.isBatchEdit ? MetadataBatchValuePicker(
            supports: { fieldKey in viewModel.canPickBatchValue(for: fieldKey) },
            choices: { fieldKey in viewModel.batchValueChoices(for: fieldKey) },
            apply: { fieldKey, value in
                // Let the popover close and the field show the value before the save and the
                // panel/grid refresh it triggers run, so the click feels immediate.
                Task { @MainActor in
                    await Task.yield()
                    flushBufferedFields()
                    guard viewModel.applyBatchValueChoice(value, for: fieldKey) else { return }
                    commitEdits()
                    viewModel.copyPendingBatchAnchors()
                }
            }
        ) : nil)
        .environment(\.metadataEditorSelection, viewModel.selectedURLs)
        .environment(\.metadataEditorBufferLoadID, viewModel.editorBufferLoadID)
        .environment(\.metadataEditorCurrentLoadID, MetadataEditorCurrentLoadIDReader(viewModel: viewModel))
        .environment(\.metadataProgrammaticFocusRequest, programmaticFocusRequest)
        .sheet(isPresented: $isShowingVariableReference) {
            VariableReferenceView(
                isPresented: $isShowingVariableReference,
                onInsert: insertVariable
            )
        }
        .onKeyPress("m") {
            guard NSEvent.modifierFlags.contains(.option),
                  !viewModel.isBatchEdit,
                  viewModel.originalImageMetadata != nil else {
                return .ignored
            }
            guard viewModel.hasXmpMetadata else { return .ignored }
            let next: MetadataReferenceSource = viewModel.metadataReferenceSource == .embedded ? .xmp : .embedded
            viewModel.applyReferenceSource(next)
            return .handled
        }
        .onKeyPress(.escape) {
            guard focusedField != nil else { return .ignored }
            // Escape cancels an input-method composition; let the text view handle it.
            if (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true { return .ignored }
            focusedField = nil
            browserViewModel.shouldRestoreGridFocus = true
            return .handled
        }
        .onKeyPress(.space) {
            guard NSEvent.modifierFlags.contains(.option) else { return .ignored }
            return openCaptionAutocomplete() ? .handled : .ignored
        }
        .onChange(of: commandRouter.latestDelivery) { _, delivery in
            guard let delivery else { return }
            switch delivery.command {
            case .showRawMetadata:
                guard !viewModel.isBatchEdit, viewModel.selectedCount == 1 else { return }
                showingRawMetadata = true
            case .showVariableReference:
                openVariableReferenceFromShortcut()
            case .restoreCaptionEditorFocus:
                guard captionFlushCoordinator != nil,
                      let key = lastCaptionEditorFocusKey else { return }
                DispatchQueue.main.async { focusedField = key }
            default:
                break
            }
        }
        .onAppear {
            viewModel.registerVariableRecoveryEditorBarrier(owner: captionFlushOwner) {
                try flushCaptionEditorBuffer()
            }
            StructuredKeywordsCoordinator.shared.register(owner: captionFlushOwner) { expanded in
                addStructuredKeywords(expanded)
            }
            captionFlushCoordinator?.register(
                owner: captionFlushOwner,
                currentImageURL: { viewModel.selectedURLs.count == 1 ? viewModel.selectedURLs.first : nil },
                compositionState: {
                    guard focusedField != nil,
                          let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
                          editor.hasMarkedText() else {
                        return .committed
                    }
                    return .active
                },
                capturePersistence: { try captureCaptionDraftPersistence() },
                persistenceFailure: { message in
                    viewModel.reportCaptionPersistenceFailure(
                        Self.captionSaveFailureMessage(
                            for: captionFlushCoordinator?.currentQueueFailure?.photoURL.map { [$0] } ?? viewModel.selectedURLs,
                            cause: message),
                        requestID: captionFlushCoordinator?.currentQueueFailure?.id)
                },
                handler: { try flushCaptionEditorBuffer() }
            )
        }
        .onDisappear {
            commitDebounceTask?.cancel()
            commitDebounceTask = nil
            saveConfirmationHideTask?.cancel()
            saveConfirmationHideTask = nil
            programmaticFocusTask?.cancel()
            programmaticFocusTask = nil
            programmaticFocusRequest = nil
            historyRestoreTask?.cancel()
            cancelQuickListCreation()
            viewModel.unregisterVariableRecoveryEditorBarrier(owner: captionFlushOwner)
            StructuredKeywordsCoordinator.shared.unregister(owner: captionFlushOwner)
            captionFlushCoordinator?.unregister(owner: captionFlushOwner)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification)) { notification in
            guard !isShowingVariableReference, !isShowingDescriptionVariables,
                  let key = focusedField,
                  let editor = notification.object as? NSTextView,
                  editor.window === NSApp.keyWindow else {
                return
            }
            fieldSelections[key] = editor.selectedRange()
        }
        .onChange(of: focusedField) { _, newValue in
            configureSystemWritingAssistance(for: newValue)
            let metadataField = newValue.flatMap(MetadataFieldID.init(rawValue:))
            if newValue != nil { lastCaptionEditorFocusKey = newValue }
            onFocusedFieldChanged?(metadataField)
            guard !isShowingVariableReference, !isShowingDescriptionVariables,
                  let key = newValue,
                  let editor = NSApp.keyWindow?.firstResponder as? NSTextView else {
                return
            }
            fieldSelections[key] = editor.selectedRange()
        }
        .onChange(of: viewModel.metadataSaveConfirmationCount) { _, newValue in
            guard newValue > 0, viewModel.saveError == nil else { return }
            saveConfirmationHideTask?.cancel()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
                showingSaveConfirmation = true
            }
            saveConfirmationHideTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2.0))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.35)) {
                    showingSaveConfirmation = false
                }
            }
        }
        .onChange(of: viewModel.isSaving) { _, isSaving in
            if isSaving {
                saveConfirmationHideTask?.cancel()
                showingSaveConfirmation = false
            }
        }
        .onChange(of: viewModel.saveError) { _, error in
            if error != nil {
                saveConfirmationHideTask?.cancel()
                showingSaveConfirmation = false
            }
        }
        .onChange(of: viewModel.selectedURLs) { _, _ in
            saveConfirmationHideTask?.cancel()
            showingSaveConfirmation = false
            showingC2PAForceWritePopover = false
        }
        .alert("Discard Pending Changes?", isPresented: $viewModel.showDiscardConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Discard", role: .destructive) {
                let task = viewModel.discardPendingChanges()
                Task { @MainActor in
                    await task?.value
                    onPendingStatusChanged?()
                    // Show the photos' written metadata again (batch discard clears the editor).
                    viewModel.loadMetadata(for: browserViewModel.selectedImages,
                                           folderURL: browserViewModel.currentFolderURL)
                }
            }
        } message: {
            Text("The unwritten metadata drafts for the selected photo(s) will be deleted. Metadata already written to the files is not changed.")
        }
        .fileImporter(
            isPresented: $showingListFilePicker,
            allowedContentTypes: [.plainText],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                let target = listFilePickerTarget
                Task {
                    do {
                        // Imports merge into the managed list (never replace it).
                        let added: Int
                        switch target {
                        case .keywords:
                            added = try await settingsViewModel.setKeywordsListURL(url)
                        case .personShown:
                            added = try await settingsViewModel.setPersonShownListURL(url)
                        case .copyright:
                            added = try await settingsViewModel.setCopyrightListURL(url)
                        case .creator:
                            added = try await settingsViewModel.setCreatorListURL(url)
                        case .credit:
                            added = try await settingsViewModel.setCreditListURL(url)
                        case .city:
                            added = try await settingsViewModel.setCityListURL(url)
                        case .country:
                            added = try await settingsViewModel.setCountryListURL(url)
                        case .event:
                            added = try await settingsViewModel.setEventListURL(url)
                        }
                        let listName = String(localized: "\(target.quickListType.displayName) Quick List")
                        let title: String = switch added {
                        case 0: String(localized: "No new entries for \(listName)")
                        case 1: String(localized: "Added 1 entry to \(listName)")
                        default: String(localized: "Added \(added) entries to \(listName)")
                        }
                        viewModel.notice = MetadataPanelNotice(
                            title: title,
                            detail: [url.lastPathComponent],
                            severity: .info
                        )
                    } catch {
                        let description = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        viewModel.notice = MetadataPanelNotice(
                            title: String(localized: "Quick list import failed"),
                            detail: [description],
                            severity: .error
                        )
                    }
                }
            }
        }
        .onChange(of: focusedField) { oldValue, newValue in
            guard oldValue != nil, oldValue != newValue else { return }
            flushBufferedFields()
            commitDebounceTask?.cancel()
            // Do not let an otherwise empty focus-loss debounce capture a later programmatic
            // mutation, such as an instant template's unresolved variable placeholders.
            guard viewModel.hasUnpersistedEditorChanges else { return }
            commitDebounceTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                commitEdits()
            }
        }
        .onChange(of: showingCaptionAutocomplete) { wasShowing, isShowing in
            onAutocompletePresentationChanged?(isShowing)
            guard wasShowing, !isShowing else { return }
            restoreCaptionAutocompleteFocus()
        }
    }

    /// Synchronously crosses only the AppKit-to-model barrier. Caption navigation captures the
    /// resulting immutable draft and queues disk persistence separately, so focus never waits on
    /// JSON/XMP I/O. The ordinary metadata panel keeps its configured write mode.
    private func flushCaptionEditorBuffer() throws {
        commitDebounceTask?.cancel()
        if viewModel.isLoading, !hasEditsDuringLoad() {
            // A load owns the editor, so buffered text could not be published — but nothing was
            // typed for it either. Treat it as nothing to flush rather than blocking navigation,
            // Close, or app deactivation behind a slow (or hung) load.
            guard viewModel.currentFolderURL != nil else {
                throw CaptionWorkspaceFlushError.sidecarUnavailable
            }
            return
        }
        guard flushBufferedFields(includingPendingTokens: true) else {
            throw CaptionWorkspaceFlushError.persistenceFailed(
                String(localized: "Finish the active text composition or wait for the photo to load before saving Caption edits.")
            )
        }
        guard viewModel.currentFolderURL != nil else {
            throw CaptionWorkspaceFlushError.sidecarUnavailable
        }
    }

    private func captureCaptionDraftPersistence() throws -> CaptionDraftPersistence? {
        let persistence = try viewModel.captureCaptionDraftPersistence()
        if persistence != nil {
            onPendingStatusChanged?()
        }
        return persistence
    }

    private func performHistoryRestore(_ target: MetadataViewModel.HistoryRestoreTarget) {
        commitDebounceTask?.cancel()
        showingHistoryPopover = false
        guard let task = viewModel.prepareHistoryRestore(target,
            coordinator: captionFlushCoordinator ?? .shared,
            hasLiveCaptionEditor: captionFlushCoordinator != nil,
            captureEditor: { try flushCaptionEditorBuffer() }) else { return }
        historyRestoreTask = task
        Task { @MainActor in
            await task.value
            onPendingStatusChanged?()
        }
    }

    // MARK: - Rating & Label

    /// Observes `firstSelectedImage` (and so the whole `images` array) in its own small body,
    /// so a rating/label change on any photo re-evaluates only this row, not the full panel.
    private var ratingAndLabelSection: some View {
        MetadataRatingAndLabelRow(browserViewModel: browserViewModel)
    }

    private struct ProgrammaticFocusTrigger: Equatable {
        let field: MetadataFieldID?
        let token: Int
    }

    private func applyProgrammaticFocus(_ field: MetadataFieldID, scrollProxy: ScrollViewProxy) {
        programmaticFocusTask?.cancel()
        let wasCollapsed = field == .extendedDescription && !showExtendedDescription
        if wasCollapsed {
            showExtendedDescription = true
        }
        withAnimation(.easeInOut(duration: 0.2)) {
            scrollProxy.scrollTo(field.rawValue, anchor: .center)
        }
        let request = MetadataProgrammaticFocusRequest(key: field.rawValue, id: UUID())
        programmaticFocusTask = Task { @MainActor in
            if wasCollapsed {
                try? await Task.sleep(for: .milliseconds(50))
            } else {
                await Task.yield()
            }
            guard !Task.isCancelled else { return }
            focusedField = field.rawValue
            programmaticFocusRequest = request
            await Task.yield()
            guard !Task.isCancelled else { return }
            if programmaticFocusRequest?.id == request.id {
                programmaticFocusRequest = nil
            }
        }
    }

    private func variableProvenanceToggleHelp(hasSpans: Bool, hasStale: Bool) -> String {
        if hasStale {
            return showVariableProvenance
                ? String(localized: "Hide tracked variables overlay (updates available)")
                : String(localized: "Show tracked variables overlay (underlying data changed)")
        }
        if hasSpans {
            return showVariableProvenance
                ? String(localized: "Hide tracked variables overlay")
                : String(localized: "Show tracked variables and empty anchors in Description")
        }
        return showVariableProvenance
            ? String(localized: "Hide tracked variables overlay (no tracked variables on this photo)")
            : String(localized: "Show tracked variables overlay (no tracked variables on this photo)")
    }

    // MARK: - Priority Fields

    @ViewBuilder
    private var priorityFieldsSection: some View {
        Section {
            editableMetadataFields
        } header: {
            HStack {
                Text("Metadata")
                    .font(.headline)
                if !viewModel.isBatchEdit, viewModel.selectedCount == 1 {
                    let hasStale = viewModel.hasAnyStaleProvenanceSpans
                    let hasSpans = viewModel.hasTrackedVariableSpans
                    Button {
                        showVariableProvenance.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "curlybraces")
                            Text("Variables")
                            if hasStale {
                                Circle()
                                    .fill(Color.orange)
                                    .frame(width: 5, height: 5)
                            }
                        }
                        .font(.caption2.weight(showVariableProvenance ? .semibold : .medium))
                        .foregroundStyle(
                            hasStale
                                ? Color.orange
                                : (showVariableProvenance ? Color.accentColor : (hasSpans ? Color.primary : Color.secondary))
                        )
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            showVariableProvenance
                                ? (hasStale ? Color.orange.opacity(0.18) : Color.accentColor.opacity(0.16))
                                : Color.primary.opacity(0.06),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    showVariableProvenance
                                        ? (hasStale ? Color.orange.opacity(0.55) : Color.accentColor.opacity(0.5))
                                        : Color.primary.opacity(0.12),
                                    lineWidth: 0.75
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .help(variableProvenanceToggleHelp(hasSpans: hasSpans, hasStale: hasStale))
                    .accessibilityLabel("Toggle tracked metadata variables overlay")
                    .accessibilityValue(showVariableProvenance ? "On" : "Off")
                    .accessibilityIdentifier("metadata.variableProvenanceToggle")
                }
                if !viewModel.isBatchEdit, viewModel.hasEmbeddedCropNotLoaded {
                    Button {
                        viewModel.importEmbeddedCrop()
                    } label: {
                        Image(systemName: "crop")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    .buttonStyle(.plain)
                    .help("Image has embedded crop metadata — click to load")
                    .accessibilityLabel("Load embedded crop metadata")
                }
                if !viewModel.isBatchEdit, viewModel.selectedCount == 1 {
                    Button {
                        showingRawMetadata = true
                    } label: {
                        Image(systemName: "chevron.left.forwardslash.chevron.right")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .help("View raw metadata (JSON)")
                    .accessibilityLabel("View raw metadata")
                    .sheet(isPresented: $showingRawMetadata) {
                        if let url = viewModel.selectedURLs.first {
                            RawMetadataView(
                                filename: url.lastPathComponent,
                                readService: browserViewModel.metadataReadService,
                                imageURL: url,
                                folderURL: browserViewModel.currentFolderURL,
                                prefersSidecarTab: viewModel.metadataReferenceSource == .xmp
                            )
                        }
                    }
                }
                Spacer()
                Button {
                    flushBufferedFields()
                    showingHistoryPopover = true
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption)
                        .foregroundStyle(viewModel.sidecarHistory.isEmpty ? .secondary : .primary)
                }
                .buttonStyle(.plain)
                .disabled(viewModel.sidecarHistory.isEmpty && !viewModel.canRestoreOriginalHistory && viewModel.variableProvenanceHistorySnapshots.isEmpty)
                .help(viewModel.sidecarHistory.isEmpty && !viewModel.canRestoreOriginalHistory && viewModel.variableProvenanceHistorySnapshots.isEmpty
                    ? "No editing history or saved original state" : "View editing history and original state")
                .accessibilityLabel("Metadata editing history")
                .popover(isPresented: $showingHistoryPopover) {
                    MetadataHistoryView(
                        history: viewModel.sidecarHistory,
                        onRestoreToPoint: { index in
                            guard viewModel.sidecarHistory.indices.contains(index) else { return }
                            performHistoryRestore(.point(viewModel.sidecarHistory[index]))
                        },
                        onRestoreOriginal: {
                            performHistoryRestore(.original)
                        },
                        onClearHistory: {
                            viewModel.clearHistory()
                            showingHistoryPopover = false
                        },
                        canRestoreOriginal: viewModel.canRestoreOriginalHistory,
                        provenanceSnapshots: viewModel.variableProvenanceHistorySnapshots,
                        onRestoreProvenanceSnapshot: { snapshot in
                            showingHistoryPopover = false
                            viewModel.restoreProvenanceHistorySnapshot(snapshot)
                        }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var editableMetadataFields: some View {
        let _ = settingsViewModel.quickListVersion

        ForEach(settingsViewModel.visibleIPTCMetadataFieldsInOrder, id: \.self) { field in
            editablePrimaryMetadataField(field)
            editableAdditionalMetadataField(field)
        }

        let structuredSections = settingsViewModel.visibleStructuredEditorialSections
        if structuredSections.isEmpty {
            EmptyView()
        } else if viewModel.isBatchEdit {
            Text("Creator contact and structured locations can be edited one image at a time.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("metadata.structuredEditorial.batchNotice")
        } else {
            StructuredEditorialMetadataEditor(
                creatorContactInfo: $viewModel.editingMetadata.creatorContactInfo,
                locationsCreated: $viewModel.editingMetadata.locationsCreated,
                locationsShown: $viewModel.editingMetadata.locationsShown,
                visibleSections: structuredSections,
                onChange: { viewModel.markChanged() },
                onCommit: { commitEdits() }
            )
        }
    }

    @ViewBuilder
    private func editablePrimaryMetadataField(_ field: MetadataFieldID) -> some View {
        if field == .title {
            EditableTextField(
                label: String(localized: "Headline"),
                text: Binding(
                    get: { viewModel.editingMetadata.title ?? "" },
                    set: { viewModel.editingMetadata.title = $0.isEmpty ? nil : $0; viewModel.markChanged() }
                ),
                placeholder: viewModel.isBatchEdit ? viewModel.batchPlaceholder(for: "title") : String(localized: "Enter headline"),
                onCommit: { commitEdits() },
                showsDifference: viewModel.fieldDiffers(\.title),
                hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("title"),
                onInsertVariable: {
                    openVariableReference(for: .title)
                },
                focusKey: "title",
                focusedField: $focusedField,
                onTabTraversalRequested: tabTraversal(from: .headline),
                inlineMentionProvider: { kind, query in
                    inlineMentionSuggestions(kind: kind, query: query)
                },
                onInlineMentionAccepted: { match, action, typedQuery in
                    handleInlineMentionAccepted(match, action: action, typedQuery: typedQuery)
                },
                onOpenMissingMentionListSettings: { missingKind in
                    openSettingsForMissingInlineMentionList(missingKind)
                },
                onInlineMentionQueryChanged: { query in
                    activePersonMentionQuery = (query?.kind == .person) ? query : nil
                }
            )
            .metadataField(.headline)
        }

        if field == .description {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("Description")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    DifferenceIndicator(differs: viewModel.fieldDiffers(\.description), fieldName: String(localized: "Description"))
                    if viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("description") {
                        MultipleValuesIndicator(fieldKey: "description")
                    }
                    Spacer()
                    if DescriptionAssistantAvailability.isAvailable {
                    Button {
                        guard flushBufferedFields(), let imageURL = viewModel.selectedURLs.first else { return }
                        descriptionAssistantSource = DescriptionAssistantRequest(
                            imageURL: imageURL, editorLoadID: viewModel.editorBufferLoadID,
                            originalDescription: viewModel.editingMetadata.description ?? "",
                            action: .grammar, language: .systemDefault(),
                            metadata: DescriptionAssistantMetadata(viewModel.editingMetadata),
                            developSettings: viewModel.editingMetadata.cameraRaw)
                    } label: {
                        Image(systemName: "wand.and.stars")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .disabled(viewModel.isBatchEdit || viewModel.isLoading || viewModel.selectedURLs.count != 1)
                    .help("Write or improve description with AI")
                    .accessibilityLabel("Description assistant")
                    .popover(item: $descriptionAssistantSource, arrowEdge: .trailing) { source in
                        DescriptionAssistantView(source: source, compact: true, openSettings: {
                            descriptionAssistantSource = nil
                            settingsViewModel.requestedDestination = .descriptionAssistant
                            openSettings()
                        }) { proposal, text in
                            guard flushBufferedFields(), !viewModel.isLoading, !viewModel.isBatchEdit,
                                  proposal.request.canApply(imageURL: viewModel.selectedURLs.first,
                                    editorLoadID: viewModel.editorBufferLoadID,
                                    description: viewModel.editingMetadata.description ?? "",
                                    metadata: DescriptionAssistantMetadata(viewModel.editingMetadata)) else { return false }
                            let previousText = viewModel.editingMetadata.description ?? ""
                            viewModel.applyTrackedTextChange(fieldKey: "description", oldText: previousText, newText: text)
                            viewModel.editingMetadata.description = text
                            viewModel.markChanged()
                            commitEdits()
                            return true
                        }
                    }
                    }

                    Button {
                        toggleDescriptionDictation()
                    } label: {
                        Group {
                            if quickDictation.isRecording {
                                Image(systemName: "mic.fill").foregroundStyle(.red)
                            } else if quickDictation.isTranscribing {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "mic")
                            }
                        }
                        .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .disabled(quickDictation.isTranscribing
                        || (!quickDictation.isRecording
                            && (viewModel.isBatchEdit || viewModel.isLoading || viewModel.selectedURLs.count != 1)))
                    .help(quickDictation.isRecording ? "Stop and insert the text" : "Dictate into the description")
                    .accessibilityLabel(quickDictation.isRecording ? "Stop dictation" : "Dictate description")
                    .accessibilityIdentifier("metadata.description.transcribe")
                    .popover(isPresented: $quickDictation.isPopoverShown, arrowEdge: .top) {
                        DescriptionTranscriptionView(session: quickDictation)
                    }

                    Button {
                        openVariableReference(for: .description, compact: true)
                    } label: {
                        Image(systemName: "curlybraces")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Variable Reference")
                    .accessibilityLabel("Variable reference for description")
                    .popover(isPresented: $isShowingDescriptionVariables, arrowEdge: .trailing) {
                        VariableReferenceView(isPresented: $isShowingDescriptionVariables, onInsert: insertVariable)
                    }
                }
                if let conflict = viewModel.descriptionConflict {
                    DescriptionConflictBanner(
                        conflict: conflict,
                        onShowComparison: {
                            comparisonConflict = conflict
                        }
                    ) { keepXMP in
                        viewModel.resolveDescriptionConflict(keepXMP: keepXMP)
                        // Save the choice so the file's description containers agree.
                        commitEdits()
                    }
                }
                BufferedTextEditor(
                    currentValue: viewModel.editingMetadata.description ?? "",
                    readCurrentValue: { viewModel.editingMetadata.description ?? "" },
                    placeholder: viewModel.isBatchEdit ? viewModel.batchPlaceholder(for: "description") : String(localized: "Enter description"),
                    focusedField: $focusedField,
                    focusKey: "description",
                    showsProvenanceOverlay: !viewModel.isBatchEdit && showVariableProvenance,
                    provenanceSpansProvider: { liveText in
                        viewModel.trackedProvenanceSpans(for: "description", currentText: liveText)
                    },
                    provenanceStalenessProvider: (!viewModel.isBatchEdit && showVariableProvenance)
                        ? { liveText in viewModel.provenanceStalenessBySpanID(for: "description", currentText: liveText) }
                        : nil,
                    onTrackedEdit: viewModel.isBatchEdit ? nil : { oldText, range, replacement, newText, anchorInsertionIndex in
                        viewModel.applyTrackedTextEdit(
                            fieldKey: "description",
                            oldText: oldText,
                            range: range,
                            replacement: replacement,
                            newText: newText,
                            emptyAnchorInsertionIndex: anchorInsertionIndex
                        )
                    },
                    onUpdateSpan: viewModel.isBatchEdit ? nil : { spanID in
                        flushBufferedFields()
                        viewModel.reprocessSingleProvenanceSpan(
                            id: spanID,
                            in: "description",
                            commitsImmediately: !commitsToHistorySidecarOnly && captionFlushCoordinator == nil
                        ) {
                            notifyPendingStatusChanged(for: viewModel.selectedURLs)
                        }
                    },
                    onDetachSpan: viewModel.isBatchEdit ? nil : { spanID in
                        flushBufferedFields()
                        viewModel.detachProvenanceSpan(id: spanID, in: "description")
                    },
                    onMoveSpan: viewModel.isBatchEdit ? nil : { spanID, targetLocation, nudgeDirection in
                        flushBufferedFields()
                        viewModel.moveProvenanceSpan(
                            id: spanID,
                            toLocation: targetLocation,
                            nudgeDirection: nudgeDirection,
                            in: "description"
                        )
                    },
                    onTextFinished: { newValue in
                        if newValue != viewModel.editingMetadata.description {
                            viewModel.editingMetadata.description = newValue
                            viewModel.markChanged()
                        }
                    },
                    onCommit: { commitEdits() },
                    onTabTraversalRequested: tabTraversal(from: .description),
                    inlineMentionProvider: { kind, query in
                        inlineMentionSuggestions(kind: kind, query: query)
                    },
                    onInlineMentionAccepted: { match, action, typedQuery in
                        handleInlineMentionAccepted(match, action: action, typedQuery: typedQuery)
                    },
                    onOpenMissingMentionListSettings: { missingKind in
                        openSettingsForMissingInlineMentionList(missingKind)
                    },
                    onInlineMentionQueryChanged: { query in
                        activePersonMentionQuery = (query?.kind == .person) ? query : nil
                    }
                )
            }
            .metadataField(.description)
            .sheet(isPresented: Binding(
                get: { comparisonConflict != nil },
                set: { if !$0 { comparisonConflict = nil } }
            )) {
                if let activeConflict = comparisonConflict {
                    DescriptionConflictComparisonSheet(conflict: activeConflict) { keepXMP in
                        comparisonConflict = nil
                        viewModel.resolveDescriptionConflict(keepXMP: keepXMP)
                        commitEdits()
                    }
                }
            }
        }

        if field == .extendedDescription {
            DisclosureGroup(isExpanded: $showExtendedDescription) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Spacer()
                        Button {
                            openVariableReference(for: .extendedDescription)
                        } label: {
                            Image(systemName: "curlybraces")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Variable Reference")
                        .accessibilityLabel("Variable reference for accessibility extended description")
                    }
                    BufferedTextEditor(
                        currentValue: viewModel.editingMetadata.extendedDescription ?? "",
                        readCurrentValue: { viewModel.editingMetadata.extendedDescription ?? "" },
                        placeholder: viewModel.isBatchEdit
                            ? viewModel.batchPlaceholder(for: "extendedDescription")
                            : String(localized: "Describe the visual content for accessibility"),
                        focusedField: $focusedField,
                        focusKey: "extendedDescription",
                        showsProvenanceOverlay: !viewModel.isBatchEdit && showVariableProvenance,
                        provenanceSpansProvider: { liveText in
                            viewModel.trackedProvenanceSpans(for: "extendedDescription", currentText: liveText)
                        },
                        provenanceStalenessProvider: (!viewModel.isBatchEdit && showVariableProvenance)
                            ? { liveText in viewModel.provenanceStalenessBySpanID(for: "extendedDescription", currentText: liveText) }
                            : nil,
                        onTrackedEdit: viewModel.isBatchEdit ? nil : { oldText, range, replacement, newText, anchorInsertionIndex in
                            viewModel.applyTrackedTextEdit(
                                fieldKey: "extendedDescription",
                                oldText: oldText,
                                range: range,
                                replacement: replacement,
                                newText: newText,
                                emptyAnchorInsertionIndex: anchorInsertionIndex
                            )
                        },
                        onUpdateSpan: viewModel.isBatchEdit ? nil : { spanID in
                            flushBufferedFields()
                            viewModel.reprocessSingleProvenanceSpan(
                                id: spanID,
                                in: "extendedDescription",
                                commitsImmediately: !commitsToHistorySidecarOnly && captionFlushCoordinator == nil
                            ) {
                                notifyPendingStatusChanged(for: viewModel.selectedURLs)
                            }
                        },
                        onDetachSpan: viewModel.isBatchEdit ? nil : { spanID in
                            flushBufferedFields()
                            viewModel.detachProvenanceSpan(id: spanID, in: "extendedDescription")
                        },
                        onMoveSpan: viewModel.isBatchEdit ? nil : { spanID, targetLocation, nudgeDirection in
                            flushBufferedFields()
                            viewModel.moveProvenanceSpan(
                                id: spanID,
                                toLocation: targetLocation,
                                nudgeDirection: nudgeDirection,
                                in: "extendedDescription"
                            )
                        },
                        onTextFinished: { newValue in
                            if newValue != viewModel.editingMetadata.extendedDescription {
                                viewModel.editingMetadata.extendedDescription = newValue
                                viewModel.markChanged()
                            }
                        },
                        onCommit: { commitEdits() },
                        onTabTraversalRequested: tabTraversal(from: .extendedDescription),
                        inlineMentionProvider: { kind, query in
                            inlineMentionSuggestions(kind: kind, query: query)
                        },
                        onInlineMentionAccepted: { match, action, typedQuery in
                            handleInlineMentionAccepted(match, action: action, typedQuery: typedQuery)
                        },
                        onOpenMissingMentionListSettings: { missingKind in
                            openSettingsForMissingInlineMentionList(missingKind)
                        },
                        onInlineMentionQueryChanged: { query in
                            activePersonMentionQuery = (query?.kind == .person) ? query : nil
                        }
                    )
                }
                .padding(.top, 2)
            } label: {
                HStack(spacing: 4) {
                    Text("Extended Description (Accessibility)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    DifferenceIndicator(differs: viewModel.fieldDiffers(\.extendedDescription), fieldName: String(localized: "Extended Description"))
                    if viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("extendedDescription") {
                        MultipleValuesIndicator(fieldKey: "extendedDescription")
                    }
                }
            }
            .metadataField(.extendedDescription)
            .accessibilityLabel("Extended Description (Accessibility), distinct from the editorial caption")
        }

        if field == .keywords {
            keywordsEditor
                .metadataField(.keywords)
        }

        if field == .personShown {
            personShownEditor
                .metadataField(.personShown)
        }

        if field == .organisationShownName {
            organisationShownNameEditor
                .metadataField(.organisationShownName)
        }

        if field == .organisationShownCode {
            organisationShownCodeEditor
                .metadataField(.organisationShownCode)
        }

        if field == .copyright {
            EditableTextField(
                label: String(localized: "Copyright"),
                text: Binding(
                    get: { viewModel.editingMetadata.copyright ?? "" },
                    set: { viewModel.editingMetadata.copyright = $0.isEmpty ? nil : $0; viewModel.markChanged() }
                ),
                placeholder: viewModel.isBatchEdit ? viewModel.batchPlaceholder(for: "copyright") : String(localized: "Enter copyright"),
                onCommit: { commitEdits() },
                showsDifference: viewModel.fieldDiffers(\.copyright),
                hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("copyright"),
                onInsertVariable: {
                    openVariableReference(for: .copyright)
                },
                onAddCurrentToQuickList: {
                    addCurrentToQuickList(type: .copyright, value: viewModel.editingMetadata.copyright)
                },
                presetList: settingsViewModel.loadCopyrightList(),
                onChooseListFile: {
                    listFilePickerTarget = .copyright
                    showingListFilePicker = true
                },
                focusKey: "copyright",
                focusedField: $focusedField
            )
            .metadataField(.copyright)
        }

        if field == .creator {
            OrderedCreatorsEditor(
                creators: $viewModel.editingMetadata.creators,
                differs: viewModel.fieldDiffers(\.creators),
                hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("creator"),
                onChange: {
                    viewModel.markChanged()
                    guard viewModel.isBatchEdit else { return }
                    let draft = viewModel.editingMetadata.creators
                    try? viewModel.setBatchMutation(
                        viewModel.editingMetadata.creators.isEmpty
                            ? .clear
                            : .overwrite(.repeatable(viewModel.editingMetadata.creators)),
                        for: .creator
                    )
                    // The batch preview normalizes lists. Keep blank editor rows available
                    // while its explicit write intent contains only completed names.
                    viewModel.editingMetadata.creators = draft
                },
                onCommit: { commitEdits() },
                focusedField: $focusedField
            )
            .metadataField(.creator)
        }

        if field == .rightsUsageTerms {
            // Multi-line: usage terms are often several sentences or a list of restrictions,
            // and xmpRights:UsageTerms (XMP only, no IIM length limit) keeps line breaks.
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text("Rights Usage Terms")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    DifferenceIndicator(differs: viewModel.fieldDiffers(\.rightsUsageTerms), fieldName: String(localized: "Rights Usage Terms"))
                    if viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("rightsUsageTerms") {
                        MultipleValuesIndicator(fieldKey: "rightsUsageTerms")
                    }
                    Spacer()
                    Button {
                        openVariableReference(for: .rightsUsageTerms)
                    } label: {
                        Image(systemName: "curlybraces")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Variable Reference")
                    .accessibilityLabel("Variable reference for rights usage terms")
                }
                BufferedTextEditor(
                    currentValue: viewModel.editingMetadata.rightsUsageTerms ?? "",
                    readCurrentValue: { viewModel.editingMetadata.rightsUsageTerms ?? "" },
                    placeholder: viewModel.isBatchEdit
                        ? viewModel.batchPlaceholder(for: "rightsUsageTerms")
                        : String(localized: "Enter permitted uses or restrictions"),
                    focusedField: $focusedField,
                    focusKey: "rightsUsageTerms",
                    onTextFinished: { newValue in
                        if newValue != viewModel.editingMetadata.rightsUsageTerms {
                            viewModel.editingMetadata.rightsUsageTerms = newValue
                            viewModel.markChanged()
                        }
                    },
                    onCommit: { commitEdits() },
                    onTabTraversalRequested: tabTraversal(from: .rightsUsageTerms)
                )
            }
            .metadataField(.rightsUsageTerms)
        }

        if field == .webStatementOfRights {
            EditableTextField(
                label: String(localized: "Web Statement of Rights"),
                text: Binding(
                    get: { viewModel.editingMetadata.webStatementOfRights ?? "" },
                    set: { viewModel.editingMetadata.webStatementOfRights = $0.isEmpty ? nil : $0; viewModel.markChanged() }
                ),
                placeholder: viewModel.isBatchEdit ? viewModel.batchPlaceholder(for: "webStatementOfRights") : "https://example.com/rights",
                onCommit: { commitEdits() },
                showsDifference: viewModel.fieldDiffers(\.webStatementOfRights),
                hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("webStatementOfRights"),
                onInsertVariable: { openVariableReference(for: .webStatementOfRights) },
                focusKey: "webStatementOfRights",
                focusedField: $focusedField
            )
            .metadataField(.webStatementOfRights)
        }

        if field == .digitalImageGUID {
            EditableTextField(
                label: String(localized: "Digital Image GUID"),
                text: Binding(
                    get: { viewModel.editingMetadata.digitalImageGUID ?? "" },
                    set: { viewModel.editingMetadata.digitalImageGUID = $0.isEmpty ? nil : $0; viewModel.markChanged() }
                ),
                placeholder: viewModel.isBatchEdit ? viewModel.batchPlaceholder(for: "digitalImageGUID") : String(localized: "Enter persistent image identifier"),
                onCommit: { commitEdits() },
                showsDifference: viewModel.fieldDiffers(\.digitalImageGUID),
                hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("digitalImageGUID"),
                onInsertVariable: { openVariableReference(for: .digitalImageGUID) },
                focusKey: "digitalImageGUID",
                focusedField: $focusedField
            )
            .metadataField(.digitalImageGUID)
        }

        if field == .imageSupplierImageID {
            EditableTextField(
                label: String(localized: "Image Supplier Image ID"),
                text: Binding(
                    get: { viewModel.editingMetadata.imageSupplierImageID ?? "" },
                    set: { viewModel.editingMetadata.imageSupplierImageID = $0.isEmpty ? nil : $0; viewModel.markChanged() }
                ),
                placeholder: viewModel.isBatchEdit ? viewModel.batchPlaceholder(for: "imageSupplierImageID") : String(localized: "Enter supplier-assigned image identifier"),
                onCommit: { commitEdits() },
                showsDifference: viewModel.fieldDiffers(\.imageSupplierImageID),
                hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("imageSupplierImageID"),
                onInsertVariable: { openVariableReference(for: .imageSupplierImageID) },
                focusKey: "imageSupplierImageID",
                focusedField: $focusedField
            )
            .metadataField(.imageSupplierImageID)
        }

        if field == .imageSupplier {
            Group {
                if viewModel.isBatchEdit {
                    BatchImageSupplierMetadataEditor(
                        selection: viewModel.batchListSelectionSummary.imageSuppliers,
                        onMutation: { mutation in
                            try? viewModel.setBatchImageSupplierMutation(mutation)
                        }
                    )
                } else {
                    ImageSupplierMetadataEditor(
                        suppliers: $viewModel.editingMetadata.imageSuppliers,
                        onChange: { viewModel.markChanged() },
                        onCommit: { commitEdits() }
                    )
                }
            }
            .metadataField(.imageSupplier)
        }

        if field == .jobId {
            EditableTextField(
                label: String(localized: "Job ID"),
                text: Binding(
                    get: { viewModel.editingMetadata.jobId ?? "" },
                    set: { viewModel.editingMetadata.jobId = $0.isEmpty ? nil : $0; viewModel.markChanged() }
                ),
                placeholder: viewModel.isBatchEdit ? viewModel.batchPlaceholder(for: "jobId") : String(localized: "Enter job ID"),
                onCommit: { commitEdits() },
                showsDifference: viewModel.fieldDiffers(\.jobId),
                hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("jobId"),
                onInsertVariable: {
                    openVariableReference(for: .jobId)
                },
                trailingLabelContent: AnyView(
                    Button {
                        settingsViewModel.addJobIdToKeywords.toggle()
                    } label: {
                        Image(systemName: settingsViewModel.addJobIdToKeywords ? "tag.fill" : "tag")
                            .font(.caption)
                            .foregroundStyle(settingsViewModel.addJobIdToKeywords ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(settingsViewModel.addJobIdToKeywords ? "Job ID will be added to keywords during variable processing (click to disable). Job IDs are not validated against the approved keywords list." : "Add Job ID to keywords during variable processing")
                    .accessibilityLabel("Add Job ID to keywords")
                    .accessibilityValue(settingsViewModel.addJobIdToKeywords ? "On" : "Off")
                ),
                focusKey: "jobId",
                focusedField: $focusedField
            )
            .metadataField(.jobId)
        }

        if field == .dateCreated {
            EditorialDateCreatedEditor(
                lexicalValue: Binding(
                    get: { viewModel.editingMetadata.dateCreated ?? "" },
                    set: { newValue in
                        let oldValue = viewModel.editingMetadata.dateCreated ?? ""
                        viewModel.editingMetadata.dateCreated = newValue.isEmpty ? nil : newValue
                        if !viewModel.isBatchEdit {
                            viewModel.applyTrackedTextChange(fieldKey: "dateCreated", oldText: oldValue, newText: newValue)
                        }
                        viewModel.markChanged()
                    }
                ),
                differs: viewModel.fieldDiffers(\.dateCreated),
                hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("dateCreated"),
                focusedField: $focusedField,
                onCommit: { commitEdits() }
            )
            .metadataField(.dateCreated)
        }
    }

    // MARK: - Classification

    @ViewBuilder
    private var classificationSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Digital Source Type")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("", selection: Binding(
                get: { viewModel.editingMetadata.digitalSourceType },
                set: {
                    viewModel.editingMetadata.digitalSourceType = $0
                    viewModel.markChanged()
                    commitEdits()
                }
            )) {
                Text("None").tag(nil as DigitalSourceType?)
                ForEach(DigitalSourceType.allCases, id: \.self) { type in
                    Text(type.displayName).tag(type as DigitalSourceType?)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .focused($focusedField, equals: MetadataFieldID.digitalSourceType.rawValue)
        }
        .metadataField(.digitalSourceType)
    }

    // MARK: - Develop

    private var usesIncrementalWhiteBalance: Bool {
        // Non-RAW files always use incremental (relative) white balance.
        // Resolved from `viewModel.selectedURLs` (the loaded photo) rather than
        // `browserViewModel.selectedImageIDs` so grid navigation doesn't re-evaluate
        // the entire metadata panel before the new selection finishes loading.
        if let url = viewModel.selectedURLs.first,
           !SupportedImageFormats.isRaw(url: url) {
            return true
        }
        let cameraRaw = viewModel.editingMetadata.cameraRaw
        if cameraRaw?.temperature != nil || cameraRaw?.tint != nil {
            return false
        }
        if cameraRaw?.incrementalTemperature != nil || cameraRaw?.incrementalTint != nil {
            return true
        }
        return false
    }

    private func updateCameraRaw(_ update: (inout CameraRawSettings) -> Void) {
        var cameraRaw = viewModel.editingMetadata.cameraRaw ?? CameraRawSettings()
        update(&cameraRaw)
        cameraRaw.hasSettings = cameraRawHasEdits(cameraRaw) ? true : nil
        viewModel.editingMetadata.cameraRaw = cameraRawHasEdits(cameraRaw) ? cameraRaw : nil
        viewModel.markChanged()
    }

    private func cameraRawHasEdits(_ cameraRaw: CameraRawSettings) -> Bool {
        cameraRaw.whiteBalance != nil
            || cameraRaw.temperature != nil
            || cameraRaw.tint != nil
            || cameraRaw.incrementalTemperature != nil
            || cameraRaw.incrementalTint != nil
            || cameraRaw.exposure2012 != nil
            || cameraRaw.contrast2012 != nil
            || cameraRaw.highlights2012 != nil
            || cameraRaw.shadows2012 != nil
            || cameraRaw.whites2012 != nil
            || cameraRaw.blacks2012 != nil
            || cameraRaw.saturation != nil
            || cameraRaw.vibrance != nil
            || cameraRaw.globalDensity != nil
            || cameraRaw.sharpness != nil
            || cameraRaw.clarity2012 != nil
            || cameraRaw.dehaze != nil
            || !(cameraRaw.filmEmulation?.isEmpty ?? true)
            || (cameraRaw.crop?.isEmpty == false)
    }

    private func toneSliderBinding(_ keyPath: WritableKeyPath<CameraRawSettings, Int?>) -> Binding<Double> {
        Binding(
            get: { Double(viewModel.editingMetadata.cameraRaw?[keyPath: keyPath] ?? 0) },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    cameraRaw[keyPath: keyPath] = Int(newValue.rounded())
                }
            }
        )
    }

    private var exposureBinding: Binding<Double> {
        Binding(
            get: { viewModel.editingMetadata.cameraRaw?.exposure2012 ?? 0.0 },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    cameraRaw.exposure2012 = (newValue * 100).rounded() / 100
                }
            }
        )
    }

    private var whiteBalanceBinding: Binding<String> {
        Binding(
            get: { viewModel.editingMetadata.cameraRaw?.whiteBalance ?? "Custom" },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    cameraRaw.whiteBalance = newValue
                }
                commitEdits()
            }
        )
    }

    private var useIncrementalWhiteBalanceBinding: Binding<Bool> {
        Binding(
            get: { usesIncrementalWhiteBalance },
            set: { enabled in
                updateCameraRaw { cameraRaw in
                    if enabled {
                        cameraRaw.temperature = nil
                        cameraRaw.tint = nil
                        if cameraRaw.incrementalTemperature == nil { cameraRaw.incrementalTemperature = 0 }
                        if cameraRaw.incrementalTint == nil { cameraRaw.incrementalTint = 0 }
                    } else {
                        cameraRaw.incrementalTemperature = nil
                        cameraRaw.incrementalTint = nil
                        if cameraRaw.temperature == nil { cameraRaw.temperature = 6500 }
                        if cameraRaw.tint == nil { cameraRaw.tint = 0 }
                    }
                }
                commitEdits()
            }
        )
    }

    private var whiteBalanceTemperatureBinding: Binding<Double> {
        Binding(
            get: {
                if usesIncrementalWhiteBalance {
                    return Double(viewModel.editingMetadata.cameraRaw?.incrementalTemperature ?? 0)
                }
                return Double(viewModel.editingMetadata.cameraRaw?.temperature ?? 6500)
            },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    if usesIncrementalWhiteBalance {
                        cameraRaw.incrementalTemperature = Int(newValue.rounded())
                    } else {
                        cameraRaw.temperature = Int(newValue.rounded())
                    }
                }
            }
        )
    }

    private var whiteBalanceTintBinding: Binding<Double> {
        Binding(
            get: {
                if usesIncrementalWhiteBalance {
                    return Double(viewModel.editingMetadata.cameraRaw?.incrementalTint ?? 0)
                }
                return Double(viewModel.editingMetadata.cameraRaw?.tint ?? 0)
            },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    if usesIncrementalWhiteBalance {
                        cameraRaw.incrementalTint = Int(newValue.rounded())
                    } else {
                        cameraRaw.tint = Int(newValue.rounded())
                    }
                }
            }
        )
    }

    private var cropEnabledBinding: Binding<Bool> {
        Binding(
            get: { viewModel.editingMetadata.cameraRaw?.crop?.hasCrop ?? false },
            set: { enabled in
                updateCameraRaw { cameraRaw in
                    if cameraRaw.crop == nil {
                        cameraRaw.crop = CameraRawCrop()
                    }
                    cameraRaw.crop?.hasCrop = enabled
                    if enabled {
                        if cameraRaw.crop?.top == nil { cameraRaw.crop?.top = 0.0 }
                        if cameraRaw.crop?.left == nil { cameraRaw.crop?.left = 0.0 }
                        if cameraRaw.crop?.bottom == nil { cameraRaw.crop?.bottom = 1.0 }
                        if cameraRaw.crop?.right == nil { cameraRaw.crop?.right = 1.0 }
                        if cameraRaw.crop?.angle == nil { cameraRaw.crop?.angle = 0.0 }
                    }
                }
                commitEdits()
            }
        )
    }

    private func cropBinding(_ keyPath: WritableKeyPath<CameraRawCrop, Double?>, defaultValue: Double) -> Binding<Double> {
        Binding(
            get: {
                guard let crop = viewModel.editingMetadata.cameraRaw?.crop else { return defaultValue }
                return crop[keyPath: keyPath] ?? defaultValue
            },
            set: { newValue in
                updateCameraRaw { cameraRaw in
                    var crop = cameraRaw.crop ?? CameraRawCrop()
                    crop[keyPath: keyPath] = newValue
                    crop.hasCrop = true
                    cameraRaw.crop = crop
                }
            }
        )
    }

    private func sliderRow(
        _ label: LocalizedStringKey,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        formatter: @escaping (Double) -> String
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(formatter(value.wrappedValue))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(
                value: value,
                in: range,
                step: step,
                onEditingChanged: { editing in
                    if !editing {
                        commitEdits()
                    }
                }
            )
            .accessibilityLabel(label)
            .accessibilityValue(formatter(value.wrappedValue))
        }
    }

    private func signedIntString(_ value: Double) -> String {
        let intValue = Int(value.rounded())
        if intValue > 0 { return "+\(intValue)" }
        return "\(intValue)"
    }

    private func signedDoubleString(_ value: Double, precision: Int = 2) -> String {
        let format = "%.\(precision)f"
        let absValue = String(format: format, abs(value))
        if value > 0 { return "+\(absValue)" }
        if value < 0 { return "-\(absValue)" }
        return absValue
    }

    @ViewBuilder
    private var developSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Develop (Camera Raw)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                if viewModel.isBatchEdit {
                    Text("Single image only")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if !viewModel.isBatchEdit {
                Picker("White Balance", selection: whiteBalanceBinding) {
                    Text("As Shot").tag("As Shot")
                    Text("Auto").tag("Auto")
                    Text("Custom").tag("Custom")
                }
                .pickerStyle(.menu)
                .font(.caption)

                Toggle("Use incremental WB values", isOn: useIncrementalWhiteBalanceBinding)
                    .toggleStyle(.switch)
                    .font(.caption)

                sliderRow(
                    usesIncrementalWhiteBalance ? "WB Temp (Inc)" : "Temperature",
                    value: whiteBalanceTemperatureBinding,
                    range: usesIncrementalWhiteBalance ? -100...100 : 2000...50000,
                    step: 1,
                    formatter: signedIntString
                )

                sliderRow(
                    usesIncrementalWhiteBalance ? "WB Tint (Inc)" : "Tint",
                    value: whiteBalanceTintBinding,
                    range: -150...150,
                    step: 1,
                    formatter: signedIntString
                )

                sliderRow(
                    "Exposure",
                    value: exposureBinding,
                    range: -5...5,
                    step: 0.01,
                    formatter: { signedDoubleString($0, precision: 2) }
                )

                sliderRow("Contrast", value: toneSliderBinding(\.contrast2012), range: -100...100, step: 1, formatter: signedIntString)
                sliderRow("Highlights", value: toneSliderBinding(\.highlights2012), range: -100...100, step: 1, formatter: signedIntString)
                sliderRow("Shadows", value: toneSliderBinding(\.shadows2012), range: -100...100, step: 1, formatter: signedIntString)
                sliderRow("Whites", value: toneSliderBinding(\.whites2012), range: -100...100, step: 1, formatter: signedIntString)
                sliderRow("Blacks", value: toneSliderBinding(\.blacks2012), range: -100...100, step: 1, formatter: signedIntString)

                Divider()
                Text("Detail")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                sliderRow("Sharpness", value: toneSliderBinding(\.sharpness), range: 0...150, step: 1, formatter: signedIntString)
                sliderRow("Clarity", value: toneSliderBinding(\.clarity2012), range: -100...100, step: 1, formatter: signedIntString)
                sliderRow("Dehaze", value: toneSliderBinding(\.dehaze), range: -100...100, step: 1, formatter: signedIntString)

                Toggle("Enable Crop", isOn: cropEnabledBinding)
                    .toggleStyle(.switch)
                    .font(.caption)

                if cropEnabledBinding.wrappedValue {
                    sliderRow("Crop Top", value: cropBinding(\.top, defaultValue: 0.0), range: 0...1, step: 0.001) {
                        String(format: "%.3f", $0)
                    }
                    sliderRow("Crop Left", value: cropBinding(\.left, defaultValue: 0.0), range: 0...1, step: 0.001) {
                        String(format: "%.3f", $0)
                    }
                    sliderRow("Crop Bottom", value: cropBinding(\.bottom, defaultValue: 1.0), range: 0...1, step: 0.001) {
                        String(format: "%.3f", $0)
                    }
                    sliderRow("Crop Right", value: cropBinding(\.right, defaultValue: 1.0), range: 0...1, step: 0.001) {
                        String(format: "%.3f", $0)
                    }
                    sliderRow("Crop Angle", value: cropBinding(\.angle, defaultValue: 0.0), range: -45...45, step: 0.1) {
                        String(format: "%.1f", $0)
                    }
                }
            }
        }
    }

    // MARK: - Remaining Metadata Fields

    @ViewBuilder
    private func editableAdditionalMetadataField(_ field: MetadataFieldID) -> some View {
        if field == .urgency {
            VStack(alignment: .leading, spacing: 2) {
                Text("Urgency")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: Binding(
                    get: { viewModel.editingMetadata.urgency },
                    set: {
                        viewModel.editingMetadata.urgency = $0
                        viewModel.markChanged()
                        commitEdits()
                    }
                )) {
                    Text("None").tag(nil as Int?)
                    if let current = viewModel.editingMetadata.urgency,
                       !(1...8).contains(current) {
                        Text("Invalid value (\(current))").tag(current as Int?)
                    }
                    ForEach(1...8, id: \.self) { urgency in
                        Text(urgency == 1 ? String(localized: "1 — Most urgent") : urgency == 8 ? String(localized: "8 — Least urgent") : String(urgency))
                            .tag(urgency as Int?)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .focused($focusedField, equals: MetadataFieldID.urgency.rawValue)
            }
            .metadataField(.urgency)
        }

        if field == .sceneCode {
            sceneCodeEditor
                .metadataField(.sceneCode)
        }

        if field == .subjectCode {
            subjectCodeEditor.metadataField(.subjectCode)
        }

        if field == .mediaTopic {
            mediaTopicEditor.metadataField(.mediaTopic)
        }

        if field == .genre {
            genreEditor.metadataField(.genre)
        }

        if field == .creatorJobTitle {
            simpleAdditionalField(
                .creatorJobTitle,
                keyPath: \.creatorJobTitle,
                variableTarget: .creatorJobTitle
            )
        }

        if field == .descriptionWriter {
            simpleAdditionalField(
                .descriptionWriter,
                keyPath: \.descriptionWriter,
                variableTarget: .descriptionWriter
            )
        }

        if field == .credit {
            EditableTextField(
                label: String(localized: "Credit"),
                text: Binding(
                    get: { viewModel.editingMetadata.credit ?? "" },
                    set: { viewModel.editingMetadata.credit = $0.isEmpty ? nil : $0; viewModel.markChanged() }
                ),
                placeholder: viewModel.isBatchEdit ? viewModel.batchPlaceholder(for: "credit") : "",
                onCommit: { commitEdits() },
                showsDifference: viewModel.fieldDiffers(\.credit),
                hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("credit"),
                onInsertVariable: {
                    openVariableReference(for: .credit)
                },
                onAddCurrentToQuickList: {
                    addCurrentToQuickList(type: .credit, value: viewModel.editingMetadata.credit)
                },
                presetList: settingsViewModel.loadCreditList(),
                onChooseListFile: {
                    listFilePickerTarget = .credit
                    showingListFilePicker = true
                },
                focusKey: "credit",
                focusedField: $focusedField
            )
            .metadataField(.credit)
        }

        if field == .source {
            simpleAdditionalField(.source, keyPath: \.source, variableTarget: .source)
        }

        if field == .city {
            EditableTextField(
                label: String(localized: "City"),
                text: Binding(
                    get: { viewModel.editingMetadata.city ?? "" },
                    set: { viewModel.editingMetadata.city = $0.isEmpty ? nil : $0; viewModel.markChanged() }
                ),
                placeholder: viewModel.isBatchEdit ? viewModel.batchPlaceholder(for: "city") : "",
                onCommit: { commitEdits() },
                showsDifference: viewModel.fieldDiffers(\.city),
                hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("city"),
                onInsertVariable: {
                    openVariableReference(for: .city)
                },
                onAddCurrentToQuickList: {
                    addCurrentToQuickList(type: .city, value: viewModel.editingMetadata.city)
                },
                presetList: settingsViewModel.loadCityList(),
                onChooseListFile: {
                    listFilePickerTarget = .city
                    showingListFilePicker = true
                },
                focusKey: "city",
                focusedField: $focusedField
            )
            .metadataField(.city)
        }

        if field == .sublocation {
            simpleAdditionalField(.sublocation, keyPath: \.sublocation, variableTarget: .sublocation)
        }

        if field == .provinceState {
            simpleAdditionalField(.provinceState, keyPath: \.provinceState, variableTarget: .provinceState)
        }

        if field == .country {
            EditableTextField(
                label: String(localized: "Country"),
                text: Binding(
                    get: { viewModel.editingMetadata.country ?? "" },
                    set: { viewModel.editingMetadata.country = $0.isEmpty ? nil : $0; viewModel.markChanged() }
                ),
                placeholder: viewModel.isBatchEdit ? viewModel.batchPlaceholder(for: "country") : "",
                onCommit: { commitEdits() },
                showsDifference: viewModel.fieldDiffers(\.country),
                hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("country"),
                onInsertVariable: {
                    openVariableReference(for: .country)
                },
                onAddCurrentToQuickList: {
                    addCurrentToQuickList(type: .country, value: viewModel.editingMetadata.country)
                },
                presetList: settingsViewModel.loadCountryList(),
                onChooseListFile: {
                    listFilePickerTarget = .country
                    showingListFilePicker = true
                },
                focusKey: "country",
                focusedField: $focusedField
            )
            .metadataField(.country)
        }

        if field == .countryCode {
            VStack(alignment: .leading, spacing: 2) {
                Text("Country Code")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: Binding(
                    get: { viewModel.editingMetadata.countryCode },
                    set: {
                        viewModel.editingMetadata.countryCode = $0
                        viewModel.markChanged()
                        commitEdits()
                    }
                )) {
                    CountryCodePickerContent(currentCode: viewModel.editingMetadata.countryCode)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .focused($focusedField, equals: MetadataFieldID.countryCode.rawValue)
            }
            .metadataField(.countryCode)
        }

        if field == .event {
            EditableTextField(
                label: String(localized: "Event"),
                text: Binding(
                    get: { viewModel.editingMetadata.event ?? "" },
                    set: { viewModel.editingMetadata.event = $0.isEmpty ? nil : $0; viewModel.markChanged() }
                ),
                placeholder: viewModel.isBatchEdit ? viewModel.batchPlaceholder(for: "event") : "",
                onCommit: { commitEdits() },
                showsDifference: viewModel.fieldDiffers(\.event),
                hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues("event"),
                onInsertVariable: {
                    openVariableReference(for: .event)
                },
                onAddCurrentToQuickList: {
                    addCurrentToQuickList(type: .event, value: viewModel.editingMetadata.event)
                },
                presetList: settingsViewModel.loadEventList(),
                onChooseListFile: {
                    listFilePickerTarget = .event
                    showingListFilePicker = true
                },
                focusKey: "event",
                focusedField: $focusedField
            )
            .metadataField(.event)
        }

        if field == .instructions {
            simpleAdditionalField(.instructions, keyPath: \.instructions, variableTarget: .instructions)
        }
    }

    private func simpleAdditionalField(
        _ field: MetadataFieldID,
        keyPath: WritableKeyPath<IPTCMetadata, String?>,
        variableTarget: VariableInsertTarget
    ) -> some View {
        EditableTextField(
            label: field.displayName,
            text: Binding(
                get: { viewModel.editingMetadata[keyPath: keyPath] ?? "" },
                set: {
                    viewModel.editingMetadata[keyPath: keyPath] = $0.isEmpty ? nil : $0
                    viewModel.markChanged()
                }
            ),
            placeholder: viewModel.isBatchEdit ? viewModel.batchPlaceholder(for: field.rawValue) : "",
            onCommit: { commitEdits() },
            showsDifference: viewModel.fieldDiffers(keyPath),
            hasMultipleValues: viewModel.isBatchEdit && viewModel.fieldHasMultipleValues(field.rawValue),
            onInsertVariable: {
                openVariableReference(for: variableTarget)
            },
            focusKey: field.rawValue,
            focusedField: $focusedField
        )
        .metadataField(field)
    }

    @ViewBuilder
    private var noticeBanner: some View {
        if let notice = viewModel.notice {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: noticeIcon(for: notice.severity))
                        .foregroundStyle(noticeColor(for: notice.severity))
                    Text(notice.title)
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button {
                        viewModel.notice = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss metadata notice")
                }
                if !notice.detail.isEmpty {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(notice.detail, id: \.self) { line in
                            Text(line)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .padding(.leading, 22)
                }
            }
            .padding(8)
            .background(noticeColor(for: notice.severity).opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private func noticeIcon(for severity: MetadataPanelNotice.Severity) -> String {
        switch severity {
        case .info: return "info.circle"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private func noticeColor(for severity: MetadataPanelNotice.Severity) -> Color {
        switch severity {
        case .info: return .accentColor
        case .warning: return .orange
        case .error: return .red
        }
    }

    // MARK: - GPS

    @ViewBuilder
    private var gpsSection: some View {
        GPSSectionView(
            latitude: Binding(
                get: { viewModel.editingMetadata.latitude },
                set: { viewModel.editingMetadata.latitude = $0 }
            ),
            longitude: Binding(
                get: { viewModel.editingMetadata.longitude },
                set: { viewModel.editingMetadata.longitude = $0 }
            ),
            onChanged: {
                viewModel.markChanged()
                commitEdits()
            },
            focusKey: "gps",
            focusedField: $focusedField,
            isBatchMode: viewModel.isBatchEdit,
            isReverseGeocoding: viewModel.isReverseGeocoding,
            geocodingError: viewModel.geocodingError,
            geocodingProgress: viewModel.geocodingProgress,
            onReverseGeocode: {
                if viewModel.isBatchEdit {
                    viewModel.reverseGeocodeSelectedImages()
                } else {
                    viewModel.reverseGeocodeCurrentLocation()
                }
            },
            selectionIdentity: AnyHashable(viewModel.selectedURLs)
        )
    }

    /// Whether the panel needs an explicit Write button instead of relying purely on
    /// automatic file/XMP commits.
    ///
    /// Mirrors Photo Mechanic: automatic modes (`writeToFile`, `writeToXMPSidecar`, and
    /// `writeToFileAndXMPSidecar`) commit directly to the image file or `.xmp` sidecar on
    /// field blur, Return, selection change, or template/variable application without requiring
    /// a confirmation click. Only `historyOnly`, Caption's history-only mode, or existing
    /// pending drafts on disk need an explicit Write button.
    static func showsExplicitWriteButton(
        mode: MetadataWriteMode,
        commitsToHistorySidecarOnly: Bool,
        selectedHavePendingSidecars: Bool
    ) -> Bool {
        commitsToHistorySidecarOnly || mode == .historyOnly || selectedHavePendingSidecars
    }

    /// Tooltip and accessibility label matching what the explicit Write button actually writes:
    /// `writeMetadataAndClearSidecar()` writes `.xmp` sidecars for RAW files and embeds into
    /// the image file for non-RAW files (even when automatic writes target `.xmp` sidecars).
    static func explicitWriteButtonLabel(for selectedURLs: [URL]) -> String {
        let allRaw = !selectedURLs.isEmpty && selectedURLs.allSatisfy { SupportedImageFormats.isRaw(url: $0) }
        return allRaw ? String(localized: "Write metadata to XMP sidecar") : String(localized: "Write metadata to image")
    }

    enum ExplicitWriteButtonPresentation: Equatable {
        /// Automatic mode without C2PA force-embed: no manual Write button (shows save confirmation indicator).
        case hidden
        /// Standard explicit Write button (History Only, Caption, or pending drafts on non-C2PA/RAW files).
        case standard(label: String)
        /// Orange danger icon with confirmation popover for explicitly embedding into C2PA-protected non-RAW files.
        case c2paForceEmbed
    }

    static func explicitWriteButtonPresentation(
        mode: MetadataWriteMode,
        commitsToHistorySidecarOnly: Bool,
        selectedHavePendingSidecars: Bool,
        selectedURLs: [URL],
        hasC2PANonRaw: Bool
    ) -> ExplicitWriteButtonPresentation {
        if hasC2PANonRaw {
            // Simple preset (.writeToFile) already embeds directly into C2PA files without ceremony.
            if !commitsToHistorySidecarOnly && !selectedHavePendingSidecars && mode == .writeToFile {
                return .hidden
            }
            return .c2paForceEmbed
        }
        guard showsExplicitWriteButton(
            mode: mode,
            commitsToHistorySidecarOnly: commitsToHistorySidecarOnly,
            selectedHavePendingSidecars: selectedHavePendingSidecars
        ) else {
            return .hidden
        }
        return .standard(label: explicitWriteButtonLabel(for: selectedURLs))
    }

    // MARK: - Action Buttons

    @ViewBuilder
    private var actionButtons: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let error = viewModel.saveError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let status = viewModel.variableProcessingStatus {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(viewModel.variableProcessingHadFailures ? .red : .secondary)
                    .accessibilityIdentifier("metadata.variableProcessingStatus")
            }

            HStack(spacing: 12) {
                let mode = MetadataWriteMode.current(forSelection: browserViewModel.selectedImages)

                if let onApplyTemplate {
                    Button {
                        onApplyTemplate()
                    } label: {
                        Image(systemName: "wand.and.stars")
                    }
                    .help("Apply Template")
                    .accessibilityLabel("Apply metadata template")
                }

                if let onSaveTemplate {
                    Button {
                        onSaveTemplate()
                    } label: {
                        Image(systemName: "doc.badge.plus")
                    }
                    .help("Save as Template")
                    .accessibilityLabel("Save metadata as template")
                }

                let hasStaleSpans = viewModel.hasAnyStaleProvenanceSpans
                Button {
                    flushBufferedFields()
                    if !commitsToHistorySidecarOnly && captionFlushCoordinator == nil {
                        let editorURLs = viewModel.selectedURLs
                        guard !viewModel.isLoading, !viewModel.isLoadingBatchMetadata,
                              !editorURLs.isEmpty,
                              Set(browserViewModel.selectedImages.map(\.url)) == Set(editorURLs) else {
                            return
                        }
                        viewModel.processVariablesForImages(browserViewModel.selectedImages)
                    } else {
                        let filename = browserViewModel.firstSelectedImage?.filename ?? ""
                        viewModel.processVariables(filename: filename)
                    }
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "curlybraces")
                            .foregroundStyle(hasStaleSpans ? Color.orange : Color.primary)
                        if hasStaleSpans {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 5, height: 5)
                                .offset(x: 2, y: -2)
                        }
                    }
                }
                .disabled(!viewModel.hasProcessableVariables || viewModel.isProcessingFolder || viewModel.isLoading || viewModel.isLoadingBatchMetadata)
                .help(hasStaleSpans
                      ? "Re-process Variables — underlying data changed for tracked variable(s)"
                      : (viewModel.hasTrackedVariableSpans && !viewModel.hasVariables
                         ? "Re-process Tracked Variables"
                         : "Process Variables"))
                .accessibilityLabel("Process metadata variables")

                if captionFlushCoordinator != nil {
                    Button {
                        _ = openCaptionAutocomplete()
                    } label: {
                        Image(systemName: "text.badge.plus")
                    }
                    .disabled(focusedCaptionAutocompleteField == nil)
                    .help(focusedCaptionAutocompleteField == nil
                        ? "Focus an eligible metadata field to show suggestions"
                        : "Show suggestions for \(focusedCaptionAutocompleteField?.displayName ?? String(localized: "field", comment: "Fallback name for a metadata field")) (⌥Space)")
                    .accessibilityLabel("Show caption suggestions")
                    .popover(isPresented: $showingCaptionAutocomplete, arrowEdge: .bottom) {
                        if let field = captionAutocompleteField {
                            CaptionAutocompletePopover(
                                field: field,
                                currentMetadata: viewModel.editingMetadata,
                                seeds: activeAutocompleteSeeds,
                                onApply: applyCaptionAutocompleteSuggestion,
                                onClose: closeCaptionAutocomplete
                            )
                        }
                    }
                }

                Spacer()

                if viewModel.isSaving {
                    ProgressView()
                        .controlSize(.small)
                } else if showingSaveConfirmation {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.green)
                        .symbolEffect(.bounce, value: viewModel.metadataSaveConfirmationCount)
                        .transition(.scale(scale: 0.7).combined(with: .opacity))
                        .help(viewModel.lastSavedDestinationDescription)
                        .accessibilityLabel(viewModel.lastSavedDestinationDescription)
                }

                if viewModel.selectedHavePendingSidecars {
                    Button {
                        viewModel.confirmDiscardPendingChanges()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .disabled(viewModel.isSaving)
                    .help("Discard Pending Changes")
                    .accessibilityLabel("Discard pending metadata changes")
                }

                // Automatic modes (Write to File, Write to XMP Sidecar, and dual write) save
                // directly without manual confirmation, matching Photo Mechanic, and display the
                // animated save confirmation indicator above. C2PA-protected non-RAW photos show
                // an orange danger icon with a confirmation popover for explicit force-embedding.
                let hasC2PANonRaw = browserViewModel.selectedImages.contains {
                    $0.hasC2PA && !SupportedImageFormats.isRaw(url: $0.url)
                }
                let knownC2PAURLs = browserViewModel.c2paURLs(among: viewModel.selectedURLs)
                switch Self.explicitWriteButtonPresentation(
                    mode: mode,
                    commitsToHistorySidecarOnly: commitsToHistorySidecarOnly,
                    selectedHavePendingSidecars: viewModel.selectedHavePendingSidecars,
                    selectedURLs: viewModel.selectedURLs,
                    hasC2PANonRaw: hasC2PANonRaw
                ) {
                case .hidden:
                    EmptyView()
                case .standard(let writeLabel):
                    Button {
                        flushBufferedFields(includingPendingTokens: true)
                        viewModel.writeMetadataAndClearSidecar()
                        onPendingStatusChanged?()
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!viewModel.canWriteMetadataToImage(knownC2PAURLs: knownC2PAURLs))
                    .help(writeLabel)
                    .accessibilityLabel(writeLabel)
                case .c2paForceEmbed:
                    Button {
                        flushBufferedFields(includingPendingTokens: true)
                        showingC2PAForceWritePopover = true
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .disabled(!viewModel.canForceEmbedC2PAMetadata(knownC2PAURLs: knownC2PAURLs))
                    .help("Write metadata directly into C2PA-protected image (invalidates Content Credentials)")
                    .accessibilityLabel("Force-write metadata to C2PA-protected image")
                    .popover(isPresented: $showingC2PAForceWritePopover, arrowEdge: .top) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                Text("C2PA-Protected Image")
                                    .font(.headline)
                            }
                            Text(
                                mode == .writeToXMPSidecar && !commitsToHistorySidecarOnly
                                    ? "Writing metadata directly into this image file will invalidate its Content Credentials. Automatic edits are already saved safely to its XMP sidecar."
                                    : "Writing metadata directly into this image file will invalidate its Content Credentials authenticity chain."
                            )
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                            HStack {
                                Spacer()
                                Button("Cancel") {
                                    showingC2PAForceWritePopover = false
                                }
                                .keyboardShortcut(.cancelAction)
                                Button("Write to Image") {
                                    showingC2PAForceWritePopover = false
                                    // Explicit "Write metadata to image" override from a sidecar mode —
                                    // the one place a C2PA embed still warrants confirmation. (Simple
                                    // resolves C2PA to .writeToFile and writes without asking.)
                                    viewModel.writeMetadataAndClearSidecar()
                                    onPendingStatusChanged?()
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                            }
                        }
                        .padding(14)
                        .frame(width: 280)
                    }
                }
            }
        }
    }
}

// MARK: - Keywords Editor With Diff

/// Rating stars, color label dots and the C2PA badge for the first selected photo.
/// A separate view so its observation of `BrowserViewModel.images` (via
/// `firstSelectedImage`) doesn't invalidate the large `MetadataPanel` body.
private struct MetadataRatingAndLabelRow: View {
    let browserViewModel: BrowserViewModel

    var body: some View {
        if let image = browserViewModel.firstSelectedImage {
            HStack(spacing: 8) {
                HStack(spacing: 1) {
                    ForEach(1...5, id: \.self) { star in
                        Button {
                            let rating = StarRating(rawValue: star) ?? .none
                            browserViewModel.setRating(image.starRating == rating ? .none : rating)
                        } label: {
                            Image(systemName: star <= image.starRating.rawValue ? "star.fill" : "star")
                                .font(.system(size: 14))
                                .frame(width: 18)
                                .foregroundStyle(star <= image.starRating.rawValue ? .yellow : .secondary.opacity(0.5))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(star) star rating")
                        .accessibilityValue(image.starRating.rawValue == star ? "Selected" : "Not selected")
                        .accessibilityHint("Select again to clear this rating")
                    }
                }

                Divider()
                    .frame(height: 14)

                HStack(spacing: 4) {
                    ForEach(ColorLabel.allCases.filter { $0 != .none }, id: \.self) { label in
                        Button {
                            browserViewModel.setLabel(image.colorLabel == label ? .none : label)
                        } label: {
                            Circle()
                                .fill(label.color!.opacity(image.colorLabel == label ? 1.0 : 0.35))
                                .frame(width: 12, height: 12)
                        }
                        .buttonStyle(.plain)
                        .help(label.displayName)
                        .accessibilityLabel("\(label.displayName) color label")
                        .accessibilityValue(image.colorLabel == label ? "Selected" : "Not selected")
                        .accessibilityHint("Select again to clear this label")
                    }
                }

                Spacer()

                if image.hasC2PA {
                    Label("C2PA", systemImage: "checkmark.seal.fill")
                        .font(.caption)
                        .foregroundStyle(.blue)
                }
            }
        }
    }
}

struct MetadataChipStructuredAction {
    enum Mode {
        case showInList
        case addToList
    }

    let mode: Mode
    let titleBadge: String?
    let sourceSummary: String?
    let helpText: String
    let accessibilityLabel: String
    let perform: () -> Void
}

struct KeywordsEditorWithDiff: View {
    let label: String
    @Binding var keywords: [String]
    var differs: Bool = false
    var hasMultipleValues: Bool = false
    var partialKeywords: [String] = []
    var selectedCount: Int = 0
    var onPromotePartial: ((String) -> Void)? = nil
    var placeholder: String = String(localized: "Add keyword")
    var onChange: (() -> Void)? = nil
    var onCommit: (() -> Void)? = nil
    var showPresetSelectionIndicator: Bool = false
    var allowsPresetToggleRemoval: Bool = false
    var onAddCurrentToQuickList: (() -> Void)? = nil
    var presetList: [String] = []
    var onChooseListFile: (() -> Void)? = nil
    var focusKey: String? = nil
    var focusedField: FocusState<String?>.Binding? = nil

    // Approved-keywords integration. All optional — other callers keep current behavior.
    var suggestionProvider: ((String) -> [ApprovedListSuggestion])? = nil
    var validator: ((String) -> KeywordValidation)? = nil
    /// Maps a committed suggestion to the full activation payload. Wired to the
    /// structured trees so accepting a typed suggestion applies the same
    /// ancestor + synonym expansion as the picker. A nil return falls back to
    /// the plain single-value commit. Expanded values bypass the validator,
    /// matching the picker's structured-tree bypass.
    var suggestionExpander: ((String) -> StructuredKeywordActivation?)? = nil
    /// Lets callers react to side payloads, such as Person Shown related
    /// `#keyword` entries. Return true when the callback changed metadata.
    var onSuggestionExpansionCommit: ((StructuredKeywordActivation) -> Bool)? = nil
    var flaggedKeywords: Set<String> = []
    var hideQuickListMenu: Bool = false
    /// When true, the first suggestion is highlighted as soon as the popover opens,
    /// so Enter commits it. Used in Warn/Strict modes.
    var autoHighlightFirstSuggestion: Bool = false
    /// When true, focusing an empty field immediately queries `suggestionProvider("")` so
    /// mission / roster prioritized people appear before the user starts typing.
    var showSuggestionsWhenEmpty: Bool = false
    /// Invoked when a Quick List menu pick is rejected by the validator. If nil,
    /// rejection falls back to the inline flash used by the typing path.
    var onValidationReject: (([String]) -> Void)? = nil
    /// When set, a tree icon appears in the toolbar that invokes this callback,
    /// typically to open the structured-keywords picker as a sheet.
    var onShowStructuredKeywords: (() -> Void)? = nil
    /// Help text for the structured-tree button. Overridden by the Person Shown
    /// field so it reads "Open Structured Person Shown picker".
    var structuredPickerHelp: String = String(localized: "Open Structured Keywords picker")
    /// When set, the overflow menu inside the quick-list popover gains an
    /// "Edit Quick List…" item. Caller is expected to present `KeywordListEditor`.
    var onEditQuickList: (() -> Void)? = nil
    /// Optional structured-list lookup for each chip's popover (Show in List / Add to List + person title).
    var chipStructuredActionProvider: ((String) -> MetadataChipStructuredAction?)? = nil

    @Environment(\.metadataEditorBuffers) private var editorBuffers
    @Environment(\.metadataEditorSelection) private var editorSelection
    @State private var pendingInputOwner = UUID()
    @State private var inputText = ""
    /// A token the validator just rejected stays typed for editing; flushes must not retry it.
    @State private var rejectedInput: String?
    @State private var promotingKeyword: String?
    @State private var visibleSuggestions: [ApprovedListSuggestion] = []
    @State private var highlightedIndex: Int? = nil
    @State private var rejectErrorMessage: String?
    @State private var isRejectFlashing: Bool = false
    @State private var rejectClearTask: Task<Void, Never>?
    @State private var rejectFlashTask: Task<Void, Never>?
    @State private var inputIsFocused: Bool = false
    @State private var quickListPopoverShown: Bool = false

    private var typeaheadEnabled: Bool { suggestionProvider != nil }
    private var quickListMenuVisible: Bool {
        (onChooseListFile != nil || onEditQuickList != nil || !presetList.isEmpty) && !hideQuickListMenu
    }
    private var popoverIsActive: Bool { typeaheadEnabled && inputIsFocused && !visibleSuggestions.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                DifferenceIndicator(differs: differs, fieldName: label)
                if hasMultipleValues {
                    MultipleValuesIndicator()
                }
                Spacer()
                if quickListMenuVisible {
                    Button {
                        abandonTypedToken()
                        quickListPopoverShown.toggle()
                    } label: {
                        Image(systemName: "list.bullet")
                            .font(.caption)
                            .foregroundStyle(presetList.isEmpty ? .secondary : .primary)
                    }
                    .buttonStyle(.borderless)
                    .help(presetList.isEmpty ? "Choose a Quick List file" : "Choose from Quick List")
                    .accessibilityLabel("Choose \(label) from Quick List")
                    .instantPopover(isPresented: $quickListPopoverShown, arrowEdge: .bottom) {
                        QuickListPicker(
                            presetList: presetList,
                            currentValues: Set(keywords),
                            allowsMultiple: true,
                            allowsToggleRemoval: allowsPresetToggleRemoval,
                            appliedBadge: String(localized: "on image"),
                            onPick: { item in
                                addPresetItem(item)
                            },
                            onRemove: { item in
                                keywords.removeAll { $0 == item }
                                onChange?()
                                onCommit?()
                            },
                            onAddCurrentToQuickList: onAddCurrentToQuickList,
                            onChooseListFile: onChooseListFile,
                            onEditQuickList: onEditQuickList,
                            onClose: { quickListPopoverShown = false }
                        )
                    }
                }
                if let onShowStructuredKeywords {
                    Button {
                        abandonTypedToken()
                        onShowStructuredKeywords()
                    } label: {
                        Image(systemName: "list.bullet.indent")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help(structuredPickerHelp)
                    .accessibilityLabel(structuredPickerHelp)
                }
            }

            FlowLayout(spacing: 4) {
                ForEach(keywords, id: \.self) { keyword in
                    let isFlagged = flaggedKeywords.contains(keyword)
                    MetadataKeywordChip(
                        text: keyword,
                        isFlagged: isFlagged,
                        structuredAction: chipStructuredActionProvider?(keyword),
                        removeAccessibilityLabel: removeChipAccessibilityLabel(for: keyword),
                        onRemove: {
                            keywords.removeAll { $0 == keyword }
                            onChange?()
                            onCommit?()
                        }
                    )
                }

                ForEach(partialKeywords, id: \.self) { keyword in
                    MetadataPartialKeywordChip(
                        text: keyword,
                        selectedCount: selectedCount,
                        isPresented: Binding(
                            get: { promotingKeyword == keyword },
                            set: { if !$0 && promotingKeyword == keyword { promotingKeyword = nil } }
                        ),
                        onOpen: {
                            abandonTypedToken()
                            promotingKeyword = keyword
                        },
                        onPromote: {
                            onPromotePartial?(keyword)
                            promotingKeyword = nil
                            onChange?()
                            onCommit?()
                        },
                        onCancel: {
                            promotingKeyword = nil
                        }
                    )
                }
            }

            inputField
                .overlay {
                    if isRejectFlashing {
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(Color.red, lineWidth: 1.5)
                            .allowsHitTesting(false)
                    }
                }
                .popover(isPresented: Binding(
                    get: { popoverIsActive },
                    set: { _ in }
                ), attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
                    suggestionsPopover
                }

            if let rejectErrorMessage {
                Text(rejectErrorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .transition(.opacity)
            }
        }
        .onChange(of: editorSelection) { _, _ in
            // A token typed for one photo must never be added to the next one.
            inputText = ""
            if inputIsFocused && showSuggestionsWhenEmpty {
                updateSuggestions(for: "")
            } else {
                dismissPopover()
            }
        }
        .onAppear { registerPendingInput() }
        .onDisappear {
            editorBuffers?.unregisterPendingInput(key: focusKey ?? label, owner: pendingInputOwner)
        }
        .onChange(of: inputText) { _, newValue in
            if newValue != rejectedInput { rejectedInput = nil }
            // Re-register so the flush uses this render's validator, not the one from onAppear.
            registerPendingInput()
            // Comma/semicolon trigger immediate commit (existing behavior). The popover
            // is deliberately bypassed so paste of "berlin, paris" doesn't expand.
            if newValue.contains(",") || newValue.contains(";") {
                addKeywords(useHighlightedSuggestion: false)
                return
            }
            updateSuggestions(for: newValue)
        }
        .onChange(of: inputIsFocused) { _, isFocused in
            // Leaving the field confirms a typed token, like Return would.
            if !isFocused {
                commitTypedTokenOnFocusLoss()
            } else if showSuggestionsWhenEmpty && inputText.trimmingCharacters(in: .whitespaces).isEmpty {
                updateSuggestions(for: "")
            }
            guard typeaheadEnabled, let focusedField, let focusKey else { return }
            if isFocused {
                focusedField.wrappedValue = focusKey
            } else if focusedField.wrappedValue == focusKey {
                focusedField.wrappedValue = nil
            }
        }
        .onChange(of: keywords) { _, _ in
            if inputIsFocused && (showSuggestionsWhenEmpty || !inputText.trimmingCharacters(in: .whitespaces).isEmpty) {
                updateSuggestions(for: inputText)
            }
        }
    }

    @ViewBuilder
    private var inputField: some View {
        if typeaheadEnabled {
            TypeaheadTextField(
                text: $inputText,
                placeholder: placeholder,
                isFocused: $inputIsFocused,
                focusKey: focusKey,
                onSubmit: { addKeywords(useHighlightedSuggestion: true) },
                onArrowDown: { moveHighlight(by: 1) },
                onArrowUp: { moveHighlight(by: -1) },
                onEscape: {
                    // Escape cancels: first the suggestions, then the typed token itself.
                    if visibleSuggestions.isEmpty { inputText = "" } else { dismissPopover() }
                }
            )
            .frame(height: 22)
        } else if let focusedField, let focusKey {
            TextField(placeholder, text: $inputText)
                .textFieldStyle(.roundedBorder)
                .font(.body)
                .focused(focusedField, equals: focusKey)
                .onSubmit { addKeywords(useHighlightedSuggestion: false) }
                .onKeyPress(.escape) {
                    // The panel's Escape then drops focus; that must not confirm the token.
                    inputText = ""
                    return .ignored
                }
                .onChange(of: focusedField.wrappedValue == focusKey) { wasFocused, isFocused in
                    if wasFocused, !isFocused { commitTypedTokenOnFocusLoss() }
                }
        } else {
            TextField(placeholder, text: $inputText)
                .textFieldStyle(.roundedBorder)
                .font(.body)
                .onSubmit { addKeywords(useHighlightedSuggestion: false) }
        }
    }

    @ViewBuilder
    private var suggestionsPopover: some View {
        TypeaheadSuggestionsList(
            suggestions: visibleSuggestions,
            highlightedIndex: $highlightedIndex,
            onSelect: commitSuggestion
        )
    }

    // MARK: Typeahead helpers

    private func updateSuggestions(for prefix: String) {
        guard let suggestionProvider else {
            visibleSuggestions = []
            highlightedIndex = nil
            return
        }
        let trimmed = prefix.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty || showSuggestionsWhenEmpty else {
            visibleSuggestions = []
            highlightedIndex = nil
            return
        }
        visibleSuggestions = suggestionProvider(trimmed)
        if visibleSuggestions.isEmpty {
            highlightedIndex = nil
        } else if autoHighlightFirstSuggestion && !trimmed.isEmpty {
            highlightedIndex = 0
        } else if let idx = highlightedIndex, idx >= visibleSuggestions.count {
            highlightedIndex = nil
        }
    }

    private func moveHighlight(by delta: Int) {
        guard !visibleSuggestions.isEmpty else { return }
        let count = visibleSuggestions.count
        switch highlightedIndex {
        case nil:
            highlightedIndex = delta > 0 ? 0 : count - 1
        case let current?:
            let next = current + delta
            if next < 0 {
                highlightedIndex = nil
            } else if next >= count {
                highlightedIndex = 0
            } else {
                highlightedIndex = next
            }
        }
    }

    private func dismissPopover() {
        visibleSuggestions = []
        highlightedIndex = nil
    }

    private func commitSuggestion(_ suggestion: ApprovedListSuggestion) {
        if let expansion = suggestionExpander?(suggestion.canonical) {
            var added: [String] = []
            for value in expansion.values where !keywords.contains(value) && !added.contains(value) {
                added.append(value)
            }
            if !added.isEmpty {
                keywords.append(contentsOf: added)
                onChange?()
            }
            let sideEffectChanged = onSuggestionExpansionCommit?(expansion) ?? false
            if !added.isEmpty || sideEffectChanged {
                onCommit?()
            }
            inputText = ""
            updateSuggestions(for: inputText)
            return
        }
        inputText = suggestion.canonical
        addKeywords(useHighlightedSuggestion: false)
    }

    // MARK: addKeywords with validation

    private func commitTypedTokenOnFocusLoss() {
        guard !inputText.trimmingCharacters(in: .whitespaces).isEmpty, inputText != rejectedInput else { return }
        addKeywords(useHighlightedSuggestion: false)
    }

    /// Opening a picker or Quick List moves focus away; a half-typed search ("ber") must not be
    /// confirmed as a value by that focus loss.
    private func abandonTypedToken() {
        inputText = ""
        dismissPopover()
    }

    private func registerPendingInput() {
        guard let editorBuffers else { return }
        let input = $inputText
        let rejected = $rejectedInput
        let commitToken = { addKeywords(useHighlightedSuggestion: false, commits: false) }
        editorBuffers.registerPendingInput(key: focusKey ?? label, owner: pendingInputOwner) {
            let token = input.wrappedValue
            guard !token.trimmingCharacters(in: .whitespaces).isEmpty,
                  token != rejected.wrappedValue else { return false }
            return commitToken()
        }
    }

    private func removeChipAccessibilityLabel(for value: String) -> String {
        switch focusKey {
        case "keywords": String(localized: "Remove keyword \(value)")
        case "personShown": String(localized: "Remove person \(value)")
        default: String(localized: "Remove \(value) from \(label)")
        }
    }

    /// `commits: false` only publishes the token to the editing model; a flush caller (navigation,
    /// Write, workspace change) owns the save that follows.
    @discardableResult
    private func addKeywords(useHighlightedSuggestion: Bool, commits: Bool = true) -> Bool {
        if useHighlightedSuggestion,
           let idx = highlightedIndex,
           idx < visibleSuggestions.count {
            commitSuggestion(visibleSuggestions[idx])
            return true
        }

        let rawParts = inputText
            .components(separatedBy: CharacterSet(charactersIn: ",;"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        var accepted: [String] = []
        var rejected: [String] = []
        for part in rawParts where !keywords.contains(part) {
            switch validator?(part) ?? .accept {
            case .accept:
                accepted.append(part)
            case .acceptCanonical(let canonical):
                if !keywords.contains(canonical) {
                    accepted.append(canonical)
                }
            case .reject:
                rejected.append(part)
            }
        }

        if !accepted.isEmpty {
            keywords.append(contentsOf: accepted)
            onChange?()
            if commits { onCommit?() }
        }

        if rejected.isEmpty {
            inputText = ""
        } else if accepted.isEmpty {
            // Keep typed text so user can edit and retry.
            rejectedInput = inputText
            flashRejectState(rejected: rejected)
        } else {
            inputText = ""
            flashRejectState(rejected: rejected)
        }

        updateSuggestions(for: inputText)
        return !accepted.isEmpty
    }

    /// Quick List menu pick. Runs the validator (canonical-cases approved entries,
    /// rejects non-approved in Strict mode). Rejections route through onValidationReject
    /// when provided so the metadata panel can surface them in the banner; otherwise
    /// they fall back to the inline flash used by the typing path.
    private func addPresetItem(_ item: String) {
        switch validator?(item) ?? .accept {
        case .accept:
            if !keywords.contains(item) {
                keywords.append(item)
                onChange?()
                onCommit?()
            }
        case .acceptCanonical(let canonical):
            if !keywords.contains(canonical) {
                keywords.append(canonical)
                onChange?()
                onCommit?()
            }
        case .reject:
            if let onValidationReject {
                onValidationReject([item])
            } else {
                flashRejectState(rejected: [item])
            }
        }
    }

    private func flashRejectState(rejected: [String]) {
        guard let first = rejected.first else { return }
        rejectErrorMessage = rejected.count > 1
            ? String(localized: "Not in approved list: \"\(first)\" (+\(rejected.count - 1) more)")
            : String(localized: "Not in approved list: \"\(first)\"")
        isRejectFlashing = true

        rejectFlashTask?.cancel()
        rejectFlashTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            isRejectFlashing = false
        }

        rejectClearTask?.cancel()
        rejectClearTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            rejectErrorMessage = nil
        }
    }
}

// MARK: - Typeahead Text Field (NSTextField wrapper for arrow-key support)

private struct MetadataKeywordChip: View {
    let text: String
    let isFlagged: Bool
    var structuredAction: MetadataChipStructuredAction? = nil
    let removeAccessibilityLabel: String
    let onRemove: () -> Void

    @State private var isHovered = false
    @State private var isShowingPopover = false

    private var chipHelpText: String {
        let base: String
        if let title = structuredAction?.titleBadge, !title.isEmpty {
            base = "\(text), \(title)"
        } else {
            base = text
        }
        return isFlagged
            ? String(localized: "\(base) — Not in approved list — click for options")
            : String(localized: "\(base) — Click for options")
    }

    var body: some View {
        HStack(spacing: 3) {
            Button {
                isShowingPopover.toggle()
            } label: {
                Text(text)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(isFlagged ? Color.orange : Color.primary)
            }
            .buttonStyle(.plain)
            .help(chipHelpText)

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(removeAccessibilityLabel)
            .help("Remove \(text)")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
            isFlagged
                ? AnyShapeStyle(.orange.opacity(isHovered ? 0.20 : 0.12))
                : AnyShapeStyle(.secondary.opacity(isHovered ? 0.28 : 0.20)),
            in: Capsule()
        )
        .overlay {
            Capsule().strokeBorder(
                isFlagged
                    ? Color.orange.opacity(isHovered ? 0.80 : 0.40)
                    : Color.primary.opacity(isHovered ? 0.45 : 0.14),
                lineWidth: isHovered ? 1.0 : 0.5
            )
        }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
        .popover(isPresented: $isShowingPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(text)
                        .font(.caption.weight(.medium))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let title = structuredAction?.titleBadge, !title.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "person.text.rectangle")
                                .font(.system(size: 9))
                            Text(title)
                                .textSelection(.enabled)
                        }
                        .font(.caption2)
                        .foregroundStyle(Color.accentColor)
                    }
                    if let sourceSummary = structuredAction?.sourceSummary, !sourceSummary.isEmpty {
                        Text(sourceSummary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if isFlagged {
                        Text("Not in approved list")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                HStack(spacing: 6) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        isShowingPopover = false
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Copy")
                    .accessibilityLabel("Copy \(text)")

                    if let structuredAction {
                        Button {
                            isShowingPopover = false
                            structuredAction.perform()
                        } label: {
                            Image(systemName: structuredAction.mode == .showInList ? "list.bullet.indent" : "text.badge.plus")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help(structuredAction.helpText)
                        .accessibilityLabel(structuredAction.accessibilityLabel)
                    }

                    Button(role: .destructive) {
                        isShowingPopover = false
                        onRemove()
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Remove")
                    .accessibilityLabel(removeAccessibilityLabel)
                }
            }
            .padding(10)
            .frame(minWidth: 140, maxWidth: 320, alignment: .leading)
        }
    }
}

private struct MetadataPartialKeywordChip: View {
    let text: String
    let selectedCount: Int
    @Binding var isPresented: Bool
    let onOpen: () -> Void
    let onPromote: () -> Void
    let onCancel: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onOpen) {
            Text(text)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(.orange)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(.orange.opacity(isHovered ? 0.20 : 0.12), in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                Color.orange.opacity(isHovered ? 0.80 : 0.30),
                lineWidth: isHovered ? 1.0 : 0.5
            )
        )
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
        .help("\(text) — Present in some images — click to copy or add to all")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Add \"\(text)\" to all \(selectedCount) images?")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        onCancel()
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .controlSize(.small)
                    .help("Copy \"\(text)\"")
                    .accessibilityLabel("Copy \(text)")

                    Button("Cancel", action: onCancel)
                        .controlSize(.small)
                    Button("Add to All", action: onPromote)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
            .frame(maxWidth: 320)
            .padding(10)
        }
    }
}

struct TypeaheadTextField: NSViewRepresentable {
    @Environment(\.metadataProgrammaticFocusRequest) private var programmaticFocusRequest
    @Binding var text: String
    let placeholder: String
    @Binding var isFocused: Bool
    var focusKey: String? = nil
    let onSubmit: () -> Void
    let onArrowDown: () -> Void
    let onArrowUp: () -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    private final class FocusAwareTextField: NSTextField {
        var onBecomeFirstResponder: (() -> Void)?

        override func becomeFirstResponder() -> Bool {
            let became = super.becomeFirstResponder()
            if became {
                onBecomeFirstResponder?()
            }
            return became
        }
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = FocusAwareTextField()
        field.onBecomeFirstResponder = { [weak coordinator = context.coordinator] in
            DispatchQueue.main.async {
                coordinator?.parent.isFocused = true
            }
        }
        field.delegate = context.coordinator
        field.placeholderString = placeholder
        field.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        field.bezelStyle = .roundedBezel
        field.isBordered = true
        field.isBezeled = true
        field.focusRingType = .default
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.cell?.usesSingleLineMode = true
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        // Keep the Coordinator's `parent` snapshot fresh so its closures see the latest state.
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        nsView.placeholderString = placeholder

        if let focusKey,
           let request = programmaticFocusRequest,
           request.key == focusKey,
           context.coordinator.lastHandledFocusRequestID != request.id {
            context.coordinator.lastHandledFocusRequestID = request.id
            DispatchQueue.main.async {
                guard let window = nsView.window else { return }
                if window.firstResponder !== nsView.currentEditor() && window.firstResponder !== nsView {
                    window.makeFirstResponder(nsView)
                }
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: TypeaheadTextField
        var lastHandledFocusRequestID: UUID?

        init(_ parent: TypeaheadTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            // Defer to the next runloop tick: this can fire during a SwiftUI
            // view-update pass, and writing the binding synchronously would
            // mutate state mid-update ("undefined behavior" warning).
            DispatchQueue.main.async { [weak self] in
                self?.parent.isFocused = true
            }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            DispatchQueue.main.async { [weak self] in
                self?.parent.isFocused = false
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
                return true
            case #selector(NSResponder.moveDown(_:)):
                parent.onArrowDown()
                return true
            case #selector(NSResponder.moveUp(_:)):
                parent.onArrowUp()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onEscape()
                return true
            default:
                return false
            }
        }
    }
}


// MARK: - Reusable Field Components

struct DifferenceIndicator: View {
    let differs: Bool
    var fieldName: String? = nil

    var body: some View {
        if differs {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
                .font(.caption)
                .help("Value differs from the saved original metadata. Changes pending.")
                .accessibilityLabel(fieldName.map { String(localized: "\($0): changes pending") } ?? String(localized: "Changes pending"))
        }
    }
}

struct MultipleValuesIndicator: View {
    @Environment(\.metadataBatchValuePicker) private var picker
    /// Editor field key. When it names a pickable text field, clicking the badge lists the
    /// selection's values and applies the chosen one to every selected photo.
    var fieldKey: String? = nil
    @State private var isShowingChoices = false

    var body: some View {
        if let picker, let fieldKey, picker.supports(fieldKey) {
            Button {
                isShowingChoices.toggle()
            } label: {
                HStack(spacing: 2) {
                    Text("Multiple")
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7, weight: .bold))
                }
                .modifier(MultipleValuesBadgeStyle())
            }
            .buttonStyle(.plain)
            .help("Show the different values and apply one to all selected photos")
            .accessibilityHint("Shows the different values and applies one to all selected photos")
            .instantPopover(isPresented: $isShowingChoices, arrowEdge: .bottom) {
                BatchValueChoicesPopover(
                    choices: picker.choices(fieldKey),
                    onPick: { value in
                        isShowingChoices = false
                        picker.apply(fieldKey, value)
                    }
                )
            }
        } else {
            Text("Multiple")
                .modifier(MultipleValuesBadgeStyle())
                .help("Selected images have different values for this field")
        }
    }
}

private struct MultipleValuesBadgeStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.caption2)
            .foregroundStyle(.white)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(.secondary, in: Capsule())
    }
}

/// The distinct values of a mixed field across the batch selection; picking one puts it in the
/// editor for every selected photo.
private struct BatchValueChoicesPopover: View {
    let choices: [BatchFieldValueChoice]
    let onPick: (String?) -> Void

    private var photoCount: Int { choices.reduce(0) { $0 + $1.count } }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Values in the selection")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(choices) { choice in
                        BatchValueChoiceRow(choice: choice) { onPick(choice.value) }
                    }
                }
            }
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: true)

            Divider()

            Text("Click a value to use it on all \(photoCount) selected photos.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        // Fixed width: the popover sizes from the ideal size, where wrapping text under a
        // min/max frame would report a one-line height and clip.
        .frame(width: 300, alignment: .leading)
    }
}

private struct BatchValueChoiceRow: View {
    let choice: BatchFieldValueChoice
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Group {
                    if let value = choice.value {
                        Text(value)
                            .foregroundStyle(.primary)
                    } else {
                        Text("No value (clear on all)")
                            .italic()
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                .lineLimit(3)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)

                if choice.hasAnchors {
                    Image(systemName: "curlybraces")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .help("Has variable anchors; picking this value copies them to the other photos")
                        .accessibilityLabel("Has variable anchors")
                }

                Text(choice.count == 1
                     ? String(localized: "1 photo")
                     : String(localized: "\(choice.count) photos"))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
                    .fixedSize()
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .background(
                isHovered ? Color.accentColor.opacity(0.15) : Color.clear,
                in: RoundedRectangle(cornerRadius: 5)
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(choice.value ?? String(localized: "Clears this field on every selected photo"))
    }
}

struct EditableTextField: View {
    @Environment(\.metadataEditorBuffers) private var editorBuffers
    @Environment(\.metadataEditorBufferLoadID) private var bufferLoadID
    @Environment(\.metadataEditorCurrentLoadID) private var currentLoadID
    @Environment(\.metadataVariableProvenanceBridge) private var provenanceBridge
    @State private var registeredLoadID: UUID?
    @State private var bufferOwner = UUID()
    let label: String
    @Binding var text: String
    var placeholder: String = ""
    var onCommit: (() -> Void)? = nil
    var showsDifference: Bool = false
    var hasMultipleValues: Bool = false
    var onInsertVariable: (() -> Void)? = nil
    var trailingLabelContent: AnyView? = nil
    var onAddCurrentToQuickList: (() -> Void)? = nil
    var presetList: [String] = []
    var onChooseListFile: (() -> Void)? = nil
    var focusKey: String? = nil
    var focusedField: FocusState<String?>.Binding? = nil
    var onTabTraversalRequested: ((Bool) -> Void)? = nil
    var inlineMentionProvider: ((InlineMentionTriggerKind, String) -> InlineMentionLookupResult)? = nil
    var onInlineMentionAccepted: ((InlineMentionMatch, InlineMentionConfirmAction, String) -> Void)? = nil
    var onOpenMissingMentionListSettings: ((InlineMentionMissingListKind) -> Void)? = nil
    var onInlineMentionQueryChanged: ((InlineMentionQuery?) -> Void)? = nil

    @State private var localText: String = ""
    @State private var synchronizedModelText: String = ""
    @State private var quickListPopoverShown: Bool = false
    @State private var provenancePopoverShown: Bool = false

    var body: some View {
        let trackedSpans = (provenanceBridge?.showsOverlay == true ? focusKey.map { provenanceBridge?.spans($0) ?? [] } : nil) ?? []
        let trackedStaleness = (!trackedSpans.isEmpty ? focusKey.map { provenanceBridge?.staleness($0) ?? [:] } : nil) ?? [:]
        let hasStaleTrackedSpan = trackedStaleness.values.contains(where: \.isStale)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                DifferenceIndicator(differs: showsDifference, fieldName: label)
                if hasMultipleValues {
                    MultipleValuesIndicator(fieldKey: focusKey)
                }
                if !trackedSpans.isEmpty, let focusKey {
                    Button {
                        provenancePopoverShown.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Text(trackedSpans.map(\.variableToken).joined(separator: " "))
                                .font(.system(.caption2, design: .monospaced))
                                .lineLimit(1)
                            if hasStaleTrackedSpan {
                                Circle()
                                    .fill(Color.orange)
                                    .frame(width: 4, height: 4)
                            }
                        }
                        .foregroundStyle(hasStaleTrackedSpan ? Color.orange : Color.accentColor)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            (hasStaleTrackedSpan ? Color.orange : Color.accentColor).opacity(0.14),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .help(hasStaleTrackedSpan
                          ? "Tracked variable has newer data — click to update or detach"
                          : "Tracked variable binding — click to inspect or detach")
                    .popover(isPresented: $provenancePopoverShown, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(trackedSpans) { span in
                                let staleness = trackedStaleness[span.id] ?? .fresh
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(span.variableToken)
                                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                                        Text(staleness.isStale ? "Stale" : "Up to date")
                                            .font(.caption2)
                                            .foregroundStyle(staleness.isStale ? .orange : .secondary)
                                    }
                                    if case .stale(_, let newRendered) = staleness {
                                        Text(newRendered.isEmpty ? String(localized: "(will clear)") : newRendered)
                                            .font(.caption)
                                            .foregroundStyle(.primary)
                                    } else if case .staleNeedsAsyncLookup = staleness {
                                        Text("GPS coordinates changed — update to reverse-geocode.")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    } else if case .staleUpstreamField = staleness {
                                        Text("A referenced field has stale variables — update to refresh both.")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    HStack(spacing: 6) {
                                        if staleness.isStale {
                                            Button("Update") {
                                                provenancePopoverShown = false
                                                provenanceBridge?.onUpdateSpan(focusKey, span.id)
                                            }
                                            .buttonStyle(.borderedProminent)
                                            .controlSize(.small)
                                        }
                                        Button("Detach") {
                                            provenancePopoverShown = false
                                            provenanceBridge?.onDetachSpan(focusKey, span.id)
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                }
                            }
                        }
                        .padding(10)
                        .frame(minWidth: 200, maxWidth: 280, alignment: .leading)
                    }
                }
                Spacer()
                if let onInsertVariable {
                    Button {
                        onInsertVariable()
                    } label: {
                        Image(systemName: "curlybraces")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Variable Reference")
                    .accessibilityLabel("Insert variable into \(label)")
                }
                if let trailingLabelContent {
                    trailingLabelContent
                }
                if !presetList.isEmpty || onChooseListFile != nil {
                    Button {
                        quickListPopoverShown.toggle()
                    } label: {
                        Image(systemName: "list.bullet")
                            .font(.caption)
                            .foregroundStyle(presetList.isEmpty ? .secondary : .primary)
                    }
                    .buttonStyle(.borderless)
                    .help(presetList.isEmpty ? "Choose a Quick List file" : "Choose from Quick List")
                    .accessibilityLabel("Choose \(label) from Quick List")
                    .instantPopover(isPresented: $quickListPopoverShown, arrowEdge: .bottom) {
                        QuickListPicker(
                            presetList: presetList,
                            currentValues: text.isEmpty ? [] : [text],
                            allowsMultiple: false,
                            compact: true,
                            onPick: { picked in
                                let previous = text
                                if let focusKey, previous != picked {
                                    provenanceBridge?.onTextChanged(focusKey, previous, picked)
                                }
                                localText = picked
                                synchronizedModelText = picked
                                text = picked
                                onCommit?()
                            },
                            onAddCurrentToQuickList: onAddCurrentToQuickList,
                            onChooseListFile: onChooseListFile,
                            onClose: { quickListPopoverShown = false }
                        )
                    }
                }
            }
            if let focusedField, let focusKey {
                let isFocused = focusedField.wrappedValue == focusKey
                if inlineMentionProvider != nil {
                    ZStack(alignment: .leading) {
                        if localText.isEmpty {
                            Text(placeholder)
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 8)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        ProvenanceTextView(
                            text: $localText,
                            placeholder: placeholder,
                            accessibilityIdentifier: "metadata.input.\(focusKey)",
                            focusedField: focusedField,
                            focusKey: focusKey,
                            showsProvenanceOverlay: false,
                            spans: [],
                            stalenessBySpanID: [:],
                            onCommit: {
                                flush()
                                onCommit?()
                            },
                            onFocusLost: { flush() },
                            onTabTraversalRequested: onTabTraversalRequested,
                            inlineMentionProvider: inlineMentionProvider,
                            onInlineMentionAccepted: onInlineMentionAccepted,
                            onOpenMissingMentionListSettings: onOpenMissingMentionListSettings,
                            onInlineMentionQueryChanged: onInlineMentionQueryChanged,
                            isSingleLine: true
                        )
                    }
                    .font(.body)
                    .frame(height: 24)
                    .background(.background, in: RoundedRectangle(cornerRadius: 5))
                    .overlay {
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(isFocused ? Color.accentColor : Color.primary.opacity(0.2))
                            .allowsHitTesting(false)
                    }
                    .onAppear { registerBuffer(key: focusKey) }
                    .onChange(of: bufferLoadID) { _, _ in registerBuffer(key: focusKey) }
                    .onDisappear { editorBuffers?.unregister(key: focusKey, owner: bufferOwner) }
                    .onChange(of: text) { _, newValue in
                        if newValue != localText { localText = newValue }
                        synchronizedModelText = newValue
                    }
                } else {
                    TextField(placeholder, text: $localText)
                        .accessibilityIdentifier("metadata.input.\(focusKey)")
                        .textFieldStyle(.roundedBorder)
                        .font(.body)
                        .focused(focusedField, equals: focusKey)
                        .onAppear { registerBuffer(key: focusKey) }
                        .onChange(of: bufferLoadID) { _, _ in registerBuffer(key: focusKey) }
                        .onDisappear { editorBuffers?.unregister(key: focusKey, owner: bufferOwner) }
                        .onChange(of: text) { _, newValue in
                            if newValue != localText { localText = newValue }
                            synchronizedModelText = newValue
                        }
                        .onChange(of: isFocused) { _, focused in
                            if !focused { flush() }
                        }
                        .onSubmit {
                            flush()
                            onCommit?()
                        }
                }
            } else {
                TextField(placeholder, text: $text)
                    .accessibilityIdentifier("metadata.input.\(focusKey ?? label)")
                    .textFieldStyle(.roundedBorder)
                    .font(.body)
                    .onSubmit {
                        onCommit?()
                    }
            }
        }
    }

    private func registerBuffer(key: String) {
        localText = text
        synchronizedModelText = text
        registeredLoadID = bufferLoadID
        let buffer = $localText
        let model = $text
        let synchronized = $synchronizedModelText
        editorBuffers?.register(key: key, owner: bufferOwner, loadID: bufferLoadID,
            read: { buffer.wrappedValue }, readModel: { model.wrappedValue },
            readSynchronizedModel: { synchronized.wrappedValue })
    }

    private func flush() {
        guard MetadataEditorBufferRegistry.mayPublishBuffer(registeredLoadID: registeredLoadID,
            currentLoadID: currentLoadID?(),
            hasMarkedText: (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true) else { return }
        // A model update (for example a Quick List choice) owns precedence until view sync.
        guard text == synchronizedModelText else { return }
        if localText != text {
            if let focusKey {
                provenanceBridge?.onTextChanged(focusKey, text, localText)
            }
            text = localText
        }
    }
}

/// Scrollable text editor that buffers keystrokes locally to prevent per-keystroke
/// re-evaluation of the parent view. Syncs on focus loss or Return.
/// Uses `ProvenanceTextView` when variable provenance tracking is wired (`onTrackedEdit != nil`)
/// so `NSTextStorage` stays pure clean text while tracking exact edit ranges and optionally
/// drawing display-only dashed underlines and empty-variable anchors.
private struct BufferedTextEditor: View {
    @Environment(\.metadataEditorBuffers) private var editorBuffers
    @Environment(\.metadataEditorBufferLoadID) private var bufferLoadID
    @Environment(\.metadataEditorCurrentLoadID) private var currentLoadID
    @State private var registeredLoadID: UUID?
    @State private var bufferOwner = UUID()
    let currentValue: String
    let readCurrentValue: () -> String
    let placeholder: String
    let focusedField: FocusState<String?>.Binding
    let focusKey: String
    var showsProvenanceOverlay: Bool = false
    var provenanceSpans: [VariableProvenanceSpan] = []
    var provenanceStalenessBySpanID: [UUID: VariableSpanStaleness] = [:]
    var provenanceSpansProvider: ((String) -> [VariableProvenanceSpan])? = nil
    var provenanceStalenessProvider: ((String) -> [UUID: VariableSpanStaleness])? = nil
    var onTrackedEdit: ((String, NSRange, String, String, Int?) -> Void)? = nil
    var onUpdateSpan: ((UUID) -> Void)? = nil
    var onDetachSpan: ((UUID) -> Void)? = nil
    var onMoveSpan: ((UUID, Int?, Int?) -> Void)? = nil
    var onTextFinished: (String?) -> Void
    var onCommit: () -> Void
    var onTabTraversalRequested: ((Bool) -> Void)?
    var inlineMentionProvider: ((InlineMentionTriggerKind, String) -> InlineMentionLookupResult)? = nil
    var onInlineMentionAccepted: ((InlineMentionMatch, InlineMentionConfirmAction, String) -> Void)? = nil
    var onOpenMissingMentionListSettings: ((InlineMentionMissingListKind) -> Void)? = nil
    var onInlineMentionQueryChanged: ((InlineMentionQuery?) -> Void)? = nil

    @State private var localText = ""
    @State private var synchronizedModelText = ""

    var body: some View {
        let isFocused = focusedField.wrappedValue == focusKey
        ZStack(alignment: .topLeading) {
            if localText.isEmpty {
                Text(placeholder)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            if onTrackedEdit != nil || inlineMentionProvider != nil {
                let resolvedSpans = provenanceSpansProvider?(localText) ?? provenanceSpans
                let resolvedStaleness = provenanceStalenessProvider?(localText) ?? provenanceStalenessBySpanID
                ProvenanceTextView(
                    text: $localText,
                    placeholder: placeholder,
                    accessibilityIdentifier: "metadata.input.\(focusKey)",
                    focusedField: focusedField,
                    focusKey: focusKey,
                    showsProvenanceOverlay: showsProvenanceOverlay,
                    spans: resolvedSpans,
                    stalenessBySpanID: resolvedStaleness,
                    onTrackedEdit: onTrackedEdit,
                    onUpdateSpan: onUpdateSpan,
                    onDetachSpan: onDetachSpan,
                    onMoveSpan: onMoveSpan,
                    onCommit: onCommit,
                    onFocusLost: { flush() },
                    onTabTraversalRequested: onTabTraversalRequested,
                    inlineMentionProvider: inlineMentionProvider,
                    onInlineMentionAccepted: onInlineMentionAccepted,
                    onOpenMissingMentionListSettings: onOpenMissingMentionListSettings,
                    onInlineMentionQueryChanged: onInlineMentionQueryChanged
                )
            } else {
                TextEditor(text: $localText)
                    .accessibilityLabel(placeholder)
                    .accessibilityIdentifier("metadata.input.\(focusKey)")
                    .scrollContentBackground(.hidden)
                    .focused(focusedField, equals: focusKey)
                    // NSTextView adds a 5 pt line-fragment inset horizontally but none vertically, so
                    // these put the caret and typed text exactly where the placeholder sits.
                    .padding(.horizontal, 3)
                    .padding(.vertical, 8)
                    .onKeyPress(.return) {
                        // Return confirms an input-method composition; never treat it as a commit.
                        if (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true {
                            return .ignored
                        }
                        if NSEvent.modifierFlags.contains(.shift) {
                            insertNewlineAtCursor()
                            return .handled
                        }
                        flush()
                        onCommit()
                        return .handled
                    }
                    .onKeyPress(.tab) {
                        handleTab(reverse: false)
                    }
                    .onKeyPress(keys: ["\u{19}"]) { _ in
                        handleTab(reverse: true)
                    }
            }
        }
            .font(.body)
            .userResizableHeight(key: "metadata.\(focusKey)", defaultHeight: 120)
            .background(.background, in: RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(isFocused ? Color.accentColor : Color.primary.opacity(0.2))
                    .allowsHitTesting(false)
            }
            .onAppear { registerBuffer() }
            .onChange(of: bufferLoadID) { _, _ in registerBuffer() }
            .onDisappear { editorBuffers?.unregister(key: focusKey, owner: bufferOwner) }
            .onChange(of: currentValue) { _, newValue in
                if newValue != localText {
                    localText = newValue
                }
                synchronizedModelText = newValue
            }
            .onChange(of: isFocused) { _, focused in
                if !focused {
                    flush()
                }
            }
    }

    private func registerBuffer() {
        localText = currentValue
        synchronizedModelText = currentValue
        registeredLoadID = bufferLoadID
        let buffer = $localText
        let synchronized = $synchronizedModelText
        editorBuffers?.register(key: focusKey, owner: bufferOwner, loadID: bufferLoadID,
            read: { buffer.wrappedValue }, readModel: readCurrentValue,
            readSynchronizedModel: { synchronized.wrappedValue })
    }

    private func flush() {
        guard MetadataEditorBufferRegistry.mayPublishBuffer(registeredLoadID: registeredLoadID,
            currentLoadID: currentLoadID?(),
            hasMarkedText: (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true) else { return }
        guard readCurrentValue() == synchronizedModelText else { return }
        let normalized = localText.isEmpty ? nil : localText
        onTextFinished(normalized)
    }

    private func handleTab(reverse: Bool) -> KeyPress.Result {
        guard let onTabTraversalRequested else { return .ignored }
        guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
              !editor.hasMarkedText() else { return .ignored }
        flush()
        onTabTraversalRequested(reverse)
        return .handled
    }

    private func insertNewlineAtCursor() {
        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
            let selection = editor.selectedRange()
            if let range = Range(selection, in: localText) {
                localText = localText.replacingCharacters(in: range, with: "\n")
                let newLocation = selection.location + 1
                DispatchQueue.main.async {
                    if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
                        editor.setSelectedRange(NSRange(location: newLocation, length: 0))
                    }
                }
            } else {
                localText.append("\n")
            }
        } else {
            localText.append("\n")
        }
    }
}

struct BatchEditBanner: View {
    let count: Int
    var isLoading: Bool = false

    var body: some View {
        HStack {
            Image(systemName: "square.on.square")
            Text("Editing \(count) images")
                .font(.subheadline.weight(.medium))
            Spacer()
            if isLoading {
                ProgressView()
                    .controlSize(.small)
                Text("Loading...")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .background(.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
    }
}

/// Unobserved storage for text-view caret ranges used imperatively when inserting variables.
/// Keeping this out of SwiftUI `@State` value storage avoids re-evaluating large editor panels
/// on every keystroke or cursor move.
final class MetadataFieldSelectionBox<Key: Hashable> {
    private var selections: [Key: NSRange] = [:]

    subscript(key: Key) -> NSRange? {
        get { selections[key] }
        set { selections[key] = newValue }
    }
}

// MARK: - Ordered Creator / Date Created editors

private struct OrderedCreatorsEditor: View {
    @Binding var creators: [String]
    let differs: Bool
    let hasMultipleValues: Bool
    let onChange: () -> Void
    let onCommit: () -> Void

    let focusedField: FocusState<String?>.Binding

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            EditableTextField(
                label: String(localized: "Creator"),
                text: Binding(
                    get: { IPTCMetadata.creatorEditorValue(creators) },
                    set: {
                        creators = IPTCMetadata.creators(fromEditorValue: $0)
                        onChange()
                    }
                ),
                placeholder: hasMultipleValues ? String(localized: "Multiple values") : String(localized: "Enter creator"),
                onCommit: onCommit,
                showsDifference: differs,
                hasMultipleValues: hasMultipleValues,
                focusKey: "creator",
                focusedField: focusedField
            )
            Text("Separate multiple creators with semicolons.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("metadata.creator.editor")
    }
}

private struct EditorialDateCreatedEditor: View {
    @Binding var lexicalValue: String
    let differs: Bool
    let hasMultipleValues: Bool
    let focusedField: FocusState<String?>.Binding
    let onCommit: () -> Void
    @State private var draft: String

    init(
        lexicalValue: Binding<String>,
        differs: Bool,
        hasMultipleValues: Bool,
        focusedField: FocusState<String?>.Binding,
        onCommit: @escaping () -> Void
    ) {
        _lexicalValue = lexicalValue
        self.differs = differs
        self.hasMultipleValues = hasMultipleValues
        self.focusedField = focusedField
        self.onCommit = onCommit
        _draft = State(initialValue: lexicalValue.wrappedValue)
    }

    private var parsed: EditorialDateCreated? {
        try? EditorialDateCreated(parsing: draft)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text("Date Created")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                DifferenceIndicator(differs: differs, fieldName: String(localized: "Date Created"))
                if hasMultipleValues { MultipleValuesIndicator(fieldKey: "dateCreated") }
            }
            TextField("YYYY-MM-DD or ISO 8601 date/time", text: $draft)
                .focused(focusedField, equals: MetadataFieldID.dateCreated.rawValue)
                .onSubmit { commitIfValid() }
                .accessibilityIdentifier("metadata.dateCreated.editor")

            if draft.isEmpty {
                Text("No editorial creation date")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if let parsed {
                Text("Precision: \(parsed.precision.rawValue); timezone: \(timeZoneDescription(parsed.timeZone))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("metadata.dateCreated.semantics")
            } else {
                Text("Use a valid ISO 8601 value; the invalid draft will not be saved.")
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("metadata.dateCreated.validationError")
            }
        }
        .onChange(of: lexicalValue) { _, value in
            guard value != draft else { return }
            draft = value
        }
        .onChange(of: draft) { _, value in
            guard value.isEmpty || (try? EditorialDateCreated(parsing: value)) != nil else { return }
            lexicalValue = value
        }
        .help("Exact ISO 8601 precision and timezone-known state are preserved in XMP.")
    }

    private func commitIfValid() {
        guard draft.isEmpty || parsed != nil else { return }
        lexicalValue = draft
        onCommit()
    }

    private func timeZoneDescription(_ value: EditorialDateCreated.TimeZoneSemantics) -> String {
        switch value {
        case .absent: return String(localized: "not applicable", comment: "Time zone of Date Created")
        case .unknown: return String(localized: "unknown", comment: "Time zone of Date Created")
        case .offsetMinutes(let minutes):
            let sign = minutes < 0 ? "−" : "+"
            let magnitude = abs(minutes)
            return String(format: "%@%02d:%02d", sign, magnitude / 60, magnitude % 60)
        }
    }
}

/// Keeps the last merged suggestion list across renders. The panel body re-evaluates on every
/// keystroke while its candidate sources rarely change, so re-merging is skipped when they match.
private final class SuggestionCandidateMemo {
    private var sources: [[String]]?
    private var result: [String] = []

    func merged(_ sources: [[String]], using merge: ([[String]]) -> [String]) -> [String] {
        if sources != self.sources {
            result = merge(sources)
            self.sources = sources
        }
        return result
    }
}

/// Isolated country-code menu items backed by the locale-cached sorted list in `ISO3166Country`
/// so typing in unrelated metadata fields never re-sorts 249 countries or runs thousands of ICU lookups.
private struct CountryCodePickerContent: View {
    let currentCode: String?

    var body: some View {
        Text("None").tag(nil as String?)
        if let current = currentCode, !ISO3166Country.isValidAlpha3(current) {
            Text("Unknown code (\(current))").tag(current as String?)
        }
        ForEach(ISO3166Country.sortedLocalizedEntries()) { entry in
            Text("\(entry.displayName) (\(entry.country.alpha3))")
                .tag(entry.country.alpha3 as String?)
        }
    }
}
