import AppKit
import SwiftUI

struct TemplateEditorView: View {
    @Bindable var viewModel: TemplateViewModel

    @State private var isShowingVariableReference = false
    @State private var isShowingPreview = true
    @State private var activeFieldID: UUID?
    @State private var affixPopoverFieldID: UUID?
    @State private var fieldSelections = MetadataFieldSelectionBox<UUID>()
    @State private var previewGlobalAffixes: [VariableAffixRule] = VariableAffixSettingsStore.loadRules()
    @State private var previewPersonTitles: [String: String] = StructuredKeywordService.personShown.allTitlesByNormalizedName()
    @State private var previewListSeparators: VariableListSeparatorSettings = VariableListSeparatorSettingsStore.load()
    @State private var previewDefaultInitials: String = AppDefaults.store.string(forKey: UserDefaultsKeys.creatorInitials) ?? ""
    @State private var previewSelectedPreset: TemplatePreviewSamplePreset = .typical
    @State private var previewSampleInput: TemplatePreviewSampleInput = TemplatePreviewSamplePreset.typical.makeInput(
        defaultInitials: AppDefaults.store.string(forKey: UserDefaultsKeys.creatorInitials) ?? ""
    )
    @State private var previewApplyMode: TemplateApplyMode = .replace
    @State private var previewResolvedVariables = true
    @State private var isEditingPreviewSampleInput = false
    @State private var autocompleteFieldID: UUID?
    @State private var autocompleteContext: TemplateVariableAutocompleteContext?
    @State private var autocompleteSuggestions: [VariableDefinition] = []
    @State private var autocompleteHighlightedIndex = 0
    @State private var dismissedAutocompleteTrigger: (fieldID: UUID, triggerLocation: Int)?
    @State private var keyMonitor = LocalEventMonitorBox()
    @FocusState private var focusedTemplateValueFieldID: UUID?
    @FocusState private var isTemplateNameFocused: Bool
    @AccessibilityFocusState private var isSaveErrorFocused: Bool

    /// Returns field keys that are already used in the template
    private var usedFieldKeys: Set<String> {
        Set(viewModel.editingTemplate.fields.map { $0.fieldKey })
    }

    /// Returns available fields that haven't been added to the template yet
    private var unusedFields: [(key: String, label: String)] {
        TemplateField.availableFields.filter { !usedFieldKeys.contains($0.key) }
    }

    /// Returns fields available for a picker, including the current field's key plus all unused fields
    /// `{…}` tokens no variable expands. Structured JSON values (suppliers, vocabularies) are
    /// skipped: their braces are data, not variables.
    static func unrecognizedVariableTokens(in value: String) -> [String] {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[{") || trimmed.hasPrefix("{\"") { return [] }
        return MetadataTemplatePlaceholderDetector.unrecognizedTokens(in: value)
    }

    private func availableFieldsForPicker(currentKey: String) -> [(key: String, label: String)] {
        TemplateField.availableFields.filter { field in
            field.key == currentKey || !usedFieldKeys.contains(field.key)
        }
    }

    var body: some View {
        let _ = (keyMonitor.handler = { event in
            handleAutocompleteKeyDown(event)
        })
        VStack(spacing: 0) {
            HStack(alignment: .center) {
                Text(viewModel.isEditingExistingTemplate ? "Edit Template" : "New Template")
                    .font(.headline)
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isShowingPreview.toggle()
                    }
                } label: {
                    Label(isShowingPreview ? "Hide Preview" : "Show Preview", systemImage: "sidebar.right")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(isShowingPreview ? "Hide the live example preview column" : "Show a live preview column with an example photo")
                .accessibilityIdentifier("templateEditor.togglePreview")
            }
            .padding(.horizontal)
            .padding(.vertical, 12)

            Divider()

            HStack(alignment: .top, spacing: 0) {
                editorColumn
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .layoutPriority(1)

                if isShowingPreview {
                    Divider()

                    TemplateEditorPreviewColumn(
                        template: viewModel.editingTemplate,
                        activeFieldID: activeFieldID,
                        globalAffixes: previewGlobalAffixes,
                        personTitles: previewPersonTitles,
                        listSeparators: previewListSeparators,
                        defaultInitials: previewDefaultInitials,
                        selectedPreset: $previewSelectedPreset,
                        sampleInput: $previewSampleInput,
                        applyMode: $previewApplyMode,
                        previewResolvedVariables: $previewResolvedVariables,
                        isEditingSampleInput: $isEditingPreviewSampleInput
                    )
                    .frame(width: 410)
                    .frame(maxHeight: .infinity)
                }
            }
            .clipped()

            Divider()

            HStack {
                Spacer()
                Button("Cancel") {
                    AccessibilityAnnouncementCenter.post(.cancellation(.templateEditing))
                    viewModel.cancelEditing()
                }
                .keyboardShortcut(.cancelAction)
                Button("Save") {
                    saveTemplate(isRecovery: false)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(viewModel.saveError == nil ? .defaultAction : nil)
                .disabled(viewModel.editingTemplate.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal)
            .padding(.vertical, 12)
        }
        .frame(
            minWidth: isShowingPreview ? 980 : 540,
            idealWidth: isShowingPreview ? 1020 : 560,
            minHeight: 620,
            idealHeight: 680
        )
        .sheet(isPresented: $isShowingVariableReference) {
            VariableReferenceView(isPresented: $isShowingVariableReference)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification)) { notification in
            guard let activeFieldID,
                  focusedTemplateValueFieldID == activeFieldID,
                  let editor = notification.object as? NSTextView,
                  editor.window === NSApp.keyWindow,
                  let field = viewModel.editingTemplate.fields.first(where: { $0.id == activeFieldID }),
                  editor.string == field.templateValue else {
                return
            }
            let selection = editor.selectedRange()
            fieldSelections[activeFieldID] = selection
            updateVariableAutocomplete(
                for: activeFieldID,
                explicitText: editor.string,
                explicitSelection: selection
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: VariableAffixSettingsStore.rulesDidChangeNotification)) { _ in
            previewGlobalAffixes = VariableAffixSettingsStore.loadRules()
        }
        .onReceive(NotificationCenter.default.publisher(for: VariableListSeparatorSettingsStore.settingsDidChangeNotification)) { _ in
            previewListSeparators = VariableListSeparatorSettingsStore.load()
        }
        .onChange(of: StructuredKeywordService.personShown.version) { _, _ in
            previewPersonTitles = StructuredKeywordService.personShown.allTitlesByNormalizedName()
        }
        .onChange(of: focusedTemplateValueFieldID) { _, newValue in
            guard let newValue else {
                // Defer slightly so a click on a suggestion inside the transient autocomplete
                // popover can fire before focus-loss cleanup clears the context.
                DispatchQueue.main.async {
                    if focusedTemplateValueFieldID == nil {
                        clearVariableAutocomplete(keepDismissed: false)
                    }
                }
                return
            }
            activeFieldID = newValue
            clearVariableAutocomplete(keepDismissed: false)
            if let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
               let field = viewModel.editingTemplate.fields.first(where: { $0.id == newValue }),
               editor.string == field.templateValue {
                let selection = editor.selectedRange()
                fieldSelections[newValue] = selection
                updateVariableAutocomplete(
                    for: newValue,
                    explicitText: editor.string,
                    explicitSelection: selection
                )
            }
        }
        .onAppear {
            isTemplateNameFocused = true
            refreshPreviewSettings()
            keyMonitor.installIfNeeded(matching: .keyDown)
        }
        .onDisappear {
            keyMonitor.remove()
            clearVariableAutocomplete(keepDismissed: false)
        }
        .onChange(of: viewModel.saveError) { _, newError in
            guard newError != nil else { return }
            DispatchQueue.main.async {
                isSaveErrorFocused = true
            }
        }
    }

    private func refreshPreviewSettings() {
        let previousInitials = previewDefaultInitials
        let updatedInitials = AppDefaults.store.string(forKey: UserDefaultsKeys.creatorInitials) ?? ""
        previewGlobalAffixes = VariableAffixSettingsStore.loadRules()
        previewPersonTitles = StructuredKeywordService.personShown.allTitlesByNormalizedName()
        previewListSeparators = VariableListSeparatorSettingsStore.load()
        previewDefaultInitials = updatedInitials
        if previewSampleInput == previewSelectedPreset.makeInput(defaultInitials: previousInitials) {
            previewSampleInput = previewSelectedPreset.makeInput(defaultInitials: updatedInitials)
        }
    }

    private var editorColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Template Name", text: $viewModel.editingTemplate.name)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Template Name")
                .focused($isTemplateNameFocused)

            HStack(spacing: 16) {
                Picker("Keyboard Shortcut", selection: $viewModel.editingTemplate.shortcutSlot) {
                    Text("None").tag(nil as Int?)
                    ForEach(1...9, id: \.self) { slot in
                        Text(KeyboardShortcutProfileRegistry.shared.templateShortcutDisplayName(slot: slot)).tag(slot as Int?)
                    }
                }
                .fixedSize()

                Spacer(minLength: 8)

                Toggle("Process variables instantly", isOn: $viewModel.editingTemplate.processInstantly)
                    .toggleStyle(.switch)
                    .fixedSize()
                    .help("After this template is applied, immediately resolve metadata variables (like {date}, {seq}, {filename}) for the images it was applied to, instead of waiting for a separate Process Variables pass.")
            }

            Divider()

            if viewModel.saveError != nil {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Template wasn’t saved", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.red)
                        .accessibilityFocused($isSaveErrorFocused)
                        .accessibilityLabel(
                            AppAccessibilityAnnouncement.failure(.templateSave).spokenText
                        )

                    Text(viewModel.saveError?.recoverySuggestion ?? String(localized: "Your edits are still here."))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack {
                        Button("Retry Save") {
                            saveTemplate(isRecovery: true)
                        }
                        .keyboardShortcut(.defaultAction)

                        Button("Save as New") {
                            saveTemplateAsNew()
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityElement(children: .contain)
            }

            HStack {
                Text("Fields")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Button {
                    isShowingVariableReference = true
                } label: {
                    Label("Variable Reference", systemImage: "curlybraces")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach($viewModel.editingTemplate.fields.identifiedElements(), id: \.wrappedValue.id) { $field in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Picker("Metadata Field", selection: $field.fieldKey) {
                                    ForEach(availableFieldsForPicker(currentKey: field.fieldKey), id: \.key) { f in
                                        Text(f.label).tag(f.key)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 120)
                                .onChange(of: field.fieldKey) { _, newKey in
                                    handleFieldKeyChange(fieldID: field.id, newKey: newKey)
                                }

                                if field.fieldKey == "digitalSourceType" {
                                    // Digital Source Type is an enum — offer its cases as a
                                    // dropdown rather than free text. The template stores the
                                    // short raw value for compatibility with existing template JSON.
                                    Picker("Digital Source Type", selection: Binding(
                                        get: { DigitalSourceType(metadataValue: $field.templateValue.wrappedValue) },
                                        set: { $field.templateValue.wrappedValue = $0?.rawValue ?? "" }
                                    )) {
                                        Text("None").tag(nil as DigitalSourceType?)
                                        ForEach(DigitalSourceType.allCases, id: \.self) { type in
                                            Text(type.displayName).tag(type as DigitalSourceType?)
                                        }
                                    }
                                    .pickerStyle(.menu)
                                    .labelsHidden()
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                } else if field.fieldKey == "urgency" {
                                    Picker("Urgency", selection: Binding(
                                        get: { Int($field.templateValue.wrappedValue) },
                                        set: { $field.templateValue.wrappedValue = $0.map(String.init) ?? "" }
                                    )) {
                                        Text("None").tag(nil as Int?)
                                        ForEach(1...8, id: \.self) { urgency in
                                            Text(urgency == 1 ? String(localized: "1 — Most urgent") : urgency == 8 ? String(localized: "8 — Least urgent") : String(urgency))
                                                .tag(urgency as Int?)
                                        }
                                    }
                                    .pickerStyle(.menu)
                                    .labelsHidden()
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                } else {
                                    let fieldID = field.id
                                    templateValueField(for: $field, fieldID: fieldID)

                                    variableMenu(for: $field)

                                    if MetadataVariableProvenance.affixFieldKeys.contains(field.fieldKey) {
                                        affixOverrideButton(for: $field)
                                    }
                                }

                                let fieldID = field.id
                                Button {
                                    removeField(id: fieldID)
                                } label: {
                                    Image(systemName: "minus.circle")
                                        .foregroundStyle(.red)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove \(TemplateField.label(for: field.fieldKey)) field")
                                .help("Remove this field from the template")
                            }
                            .accessibilityElement(children: .contain)
                            if field.templateValue.contains(VoiceMemoTranscriptVariablePolicy.token),
                               !VoiceMemoTranscriptVariablePolicy.isCompatible(templateFieldKey: field.fieldKey) {
                                Label("Choose a free-text field before using the voice-memo transcript.",
                                      systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                    .padding(.leading, 128)
                            }
                            let unknownTokens = Self.unrecognizedVariableTokens(in: field.templateValue)
                            if !unknownTokens.isEmpty {
                                Label(
                                    "Not a known variable, so it will be written as text: \(unknownTokens.joined(separator: ", "))",
                                    systemImage: "exclamationmark.triangle"
                                )
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .padding(.leading, 128)
                            }
                        }
                    }

                    Button {
                        if let firstUnused = unusedFields.first {
                            let newField = TemplateField(fieldKey: firstUnused.key, templateValue: "")
                            viewModel.editingTemplate.fields.append(newField)
                            activeFieldID = newField.id
                        }
                    } label: {
                        Label("Add Field", systemImage: "plus")
                    }
                    .buttonStyle(.plain)
                    .disabled(unusedFields.isEmpty)
                    .padding(.top, 4)
                }
                .padding(.trailing, 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding()
    }

    private func saveTemplate(isRecovery: Bool) {
        Task {
            switch await viewModel.saveEditingTemplate() {
            case .success:
                AccessibilityAnnouncementCenter.post(
                    isRecovery ? .recovery(.templateSaved) : .success(.templateSaved)
                )
            case .failure:
                // Accessibility focus moves to the fixed-copy inline failure, avoiding
                // a duplicate posted announcement for the same failed action.
                break
            }
        }
    }

    private func saveTemplateAsNew() {
        Task {
            switch await viewModel.saveEditingTemplateAsNew() {
            case .success:
                AccessibilityAnnouncementCenter.post(.recovery(.templateSaved))
            case .failure:
                break
            }
        }
    }

    @ViewBuilder
    private func templateValueField(for field: Binding<TemplateField>, fieldID: UUID) -> some View {
        let isPopoverPresented = Binding<Bool>(
            get: {
                autocompleteFieldID == fieldID
                    && focusedTemplateValueFieldID == fieldID
                    && !autocompleteSuggestions.isEmpty
            },
            set: { isPresented in
                if !isPresented && autocompleteFieldID == fieldID {
                    if let ctx = autocompleteContext {
                        dismissedAutocompleteTrigger = (fieldID: fieldID, triggerLocation: ctx.triggerLocation)
                    }
                    clearVariableAutocomplete(keepDismissed: true)
                }
            }
        )

        Group {
            if isMultilineTemplateField(field.wrappedValue.fieldKey) {
                TextField("Template value", text: field.templateValue, axis: .vertical)
                    .lineLimit(3...8)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("\(TemplateField.label(for: field.wrappedValue.fieldKey)) template value")
                    .focused($focusedTemplateValueFieldID, equals: fieldID)
                    .onTapGesture {
                        activeFieldID = fieldID
                    }
                    .onSubmit {
                        activeFieldID = fieldID
                    }
            } else {
                TextField("Template value", text: field.templateValue)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("\(TemplateField.label(for: field.wrappedValue.fieldKey)) template value")
                    .focused($focusedTemplateValueFieldID, equals: fieldID)
                    .onTapGesture {
                        activeFieldID = fieldID
                    }
                    .onSubmit {
                        activeFieldID = fieldID
                    }
            }
        }
        .onChange(of: field.wrappedValue.templateValue) { _, newValue in
            guard focusedTemplateValueFieldID == fieldID else { return }
            updateVariableAutocomplete(for: fieldID, explicitText: newValue)
        }
        .instantPopover(isPresented: isPopoverPresented, arrowEdge: .bottom) {
            let capturedContext = autocompleteContext
            TemplateVariableSuggestionsPopover(
                suggestions: autocompleteSuggestions,
                highlightedIndex: $autocompleteHighlightedIndex,
                onSelect: { suggestion in
                    acceptAutocompleteSuggestion(suggestion, for: fieldID, explicitContext: capturedContext)
                }
            )
        }
    }

    private func updateVariableAutocomplete(
        for fieldID: UUID,
        explicitText: String? = nil,
        explicitSelection: NSRange? = nil
    ) {
        guard focusedTemplateValueFieldID == fieldID,
              let field = viewModel.editingTemplate.fields.first(where: { $0.id == fieldID }) else {
            if autocompleteFieldID == fieldID {
                clearVariableAutocomplete(keepDismissed: false)
            }
            return
        }

        let text = explicitText ?? field.templateValue
        let selection: NSRange = {
            if let explicitSelection {
                return explicitSelection
            }
            if let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
               editor.string == text {
                let range = editor.selectedRange()
                fieldSelections[fieldID] = range
                return range
            }
            return fieldSelections[fieldID] ?? NSRange(location: (text as NSString).length, length: 0)
        }()

        guard let context = TemplateVariableAutocomplete.context(in: text, selection: selection) else {
            clearVariableAutocomplete(keepDismissed: false)
            return
        }

        if let dismissed = dismissedAutocompleteTrigger,
           dismissed.fieldID == fieldID,
           dismissed.triggerLocation == context.triggerLocation {
            clearVariableAutocomplete(keepDismissed: true)
            return
        }

        let matches = TemplateVariableAutocomplete.suggestions(for: context.query, fieldKey: field.fieldKey)
        guard !matches.isEmpty else {
            clearVariableAutocomplete(keepDismissed: false)
            return
        }

        let previouslyHighlightedVariable: String? = {
            guard autocompleteFieldID == fieldID,
                  autocompleteSuggestions.indices.contains(autocompleteHighlightedIndex) else {
                return nil
            }
            return autocompleteSuggestions[autocompleteHighlightedIndex].variable
        }()

        autocompleteFieldID = fieldID
        autocompleteContext = context
        autocompleteSuggestions = matches
        if let prev = previouslyHighlightedVariable,
           let preservedIndex = matches.firstIndex(where: { $0.variable == prev }) {
            autocompleteHighlightedIndex = preservedIndex
        } else {
            autocompleteHighlightedIndex = 0
        }
    }

    private func clearVariableAutocomplete(keepDismissed: Bool) {
        autocompleteFieldID = nil
        autocompleteContext = nil
        autocompleteSuggestions = []
        autocompleteHighlightedIndex = 0
        if !keepDismissed {
            dismissedAutocompleteTrigger = nil
        }
    }

    private func moveAutocompleteHighlight(by delta: Int) {
        guard !autocompleteSuggestions.isEmpty else { return }
        let count = autocompleteSuggestions.count
        autocompleteHighlightedIndex = (autocompleteHighlightedIndex + delta + count) % count
    }

    private func acceptAutocompleteSuggestion(
        _ suggestion: VariableDefinition,
        for fieldID: UUID,
        explicitContext: TemplateVariableAutocompleteContext? = nil
    ) {
        guard let context = explicitContext ?? autocompleteContext,
              let index = viewModel.editingTemplate.fields.firstIndex(where: { $0.id == fieldID }) else {
            clearVariableAutocomplete(keepDismissed: false)
            return
        }

        let currentText = viewModel.editingTemplate.fields[index].templateValue
        let (updated, newSelection) = TemplateVariableAutocomplete.applying(
            suggestion.variable,
            to: currentText,
            context: context
        )
        clearVariableAutocomplete(keepDismissed: false)
        viewModel.editingTemplate.fields[index].templateValue = updated
        fieldSelections[fieldID] = newSelection
        activeFieldID = fieldID
        focusedTemplateValueFieldID = fieldID
        applyEditorSelection(newSelection, expectedText: updated, for: fieldID)
    }

    private func applyEditorSelection(
        _ selection: NSRange,
        expectedText: String,
        for fieldID: UUID,
        remainingAttempts: Int = 3
    ) {
        DispatchQueue.main.async {
            guard focusedTemplateValueFieldID == fieldID,
                  let editor = NSApp.keyWindow?.firstResponder as? NSTextView else {
                if remainingAttempts > 1 {
                    applyEditorSelection(selection, expectedText: expectedText, for: fieldID, remainingAttempts: remainingAttempts - 1)
                }
                return
            }
            if editor.string == expectedText {
                let maxLen = (editor.string as NSString).length
                let clamped = clampedSelection(selection, maxLength: maxLen)
                editor.selectedRange = clamped
            } else if remainingAttempts > 1 {
                applyEditorSelection(selection, expectedText: expectedText, for: fieldID, remainingAttempts: remainingAttempts - 1)
            }
        }
    }

    private func handleFieldKeyChange(fieldID: UUID, newKey: String) {
        if let index = viewModel.editingTemplate.fields.firstIndex(where: { $0.id == fieldID }) {
            if !MetadataVariableProvenance.affixFieldKeys.contains(newKey) {
                viewModel.editingTemplate.fields[index].variableAffixes = nil
            }
            if newKey == "digitalSourceType",
               DigitalSourceType(metadataValue: viewModel.editingTemplate.fields[index].templateValue) == nil {
                viewModel.editingTemplate.fields[index].templateValue = ""
            } else if newKey == "urgency",
                      let urgency = Int(viewModel.editingTemplate.fields[index].templateValue),
                      !(1...8).contains(urgency) {
                viewModel.editingTemplate.fields[index].templateValue = ""
            } else if newKey == "urgency",
                      Int(viewModel.editingTemplate.fields[index].templateValue) == nil {
                viewModel.editingTemplate.fields[index].templateValue = ""
            }
        }
        if affixPopoverFieldID == fieldID {
            affixPopoverFieldID = nil
        }
        if autocompleteFieldID == fieldID {
            updateVariableAutocomplete(for: fieldID)
        }
    }

    private func removeField(id fieldID: UUID) {
        viewModel.editingTemplate.fields.removeAll { $0.id == fieldID }
        fieldSelections[fieldID] = nil
        if autocompleteFieldID == fieldID {
            clearVariableAutocomplete(keepDismissed: false)
        }
        if affixPopoverFieldID == fieldID {
            affixPopoverFieldID = nil
        }
        if activeFieldID == fieldID {
            activeFieldID = nil
        }
    }

    private func handleAutocompleteKeyDown(_ event: NSEvent) -> NSEvent? {
        guard let fieldID = autocompleteFieldID,
              focusedTemplateValueFieldID == fieldID,
              !autocompleteSuggestions.isEmpty,
              event.window === NSApp.keyWindow,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
            return event
        }
        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.hasMarkedText() {
            return event
        }

        switch event.keyCode {
        case 125: // Down arrow
            moveAutocompleteHighlight(by: 1)
            return nil
        case 126: // Up arrow
            moveAutocompleteHighlight(by: -1)
            return nil
        case 36, 76, 48: // Return, Keypad Enter, Tab
            let index = min(max(0, autocompleteHighlightedIndex), autocompleteSuggestions.count - 1)
            acceptAutocompleteSuggestion(autocompleteSuggestions[index], for: fieldID)
            return nil
        case 53: // Escape
            if let ctx = autocompleteContext {
                dismissedAutocompleteTrigger = (fieldID: fieldID, triggerLocation: ctx.triggerLocation)
            }
            clearVariableAutocomplete(keepDismissed: true)
            return nil
        default:
            return event
        }
    }

    private func isMultilineTemplateField(_ fieldKey: String) -> Bool {
        fieldKey == "description" || fieldKey == "extendedDescription"
    }

    @ViewBuilder
    private func affixOverrideButton(for field: Binding<TemplateField>) -> some View {
        let fieldID = field.wrappedValue.id
        let hasOverrides = !(field.wrappedValue.variableAffixes?.isEmpty ?? true)
        Button {
            affixPopoverFieldID = affixPopoverFieldID == fieldID ? nil : fieldID
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.caption)
                .foregroundStyle(hasOverrides ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
        .frame(width: 22)
        .help(hasOverrides
              ? "Edit field-specific conditional variable prefixes/suffixes (\(field.wrappedValue.variableAffixes?.count ?? 0) active)"
              : "Override global conditional variable prefixes/suffixes for this field")
        .accessibilityLabel("Variable prefix and suffix overrides for \(TemplateField.label(for: field.wrappedValue.fieldKey))")
        .popover(
            isPresented: Binding(
                get: { affixPopoverFieldID == fieldID },
                set: { if !$0 && affixPopoverFieldID == fieldID { affixPopoverFieldID = nil } }
            ),
            arrowEdge: .trailing
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("\(TemplateField.label(for: field.wrappedValue.fieldKey)) — Prefix & Suffix Overrides")
                    .font(.headline)
                VariableAffixRulesEditor(
                    rules: Binding(
                        get: { field.wrappedValue.variableAffixes ?? [] },
                        set: { field.wrappedValue.variableAffixes = $0.isEmpty ? nil : $0 }
                    ),
                    isOverrideMode: true,
                    globalRules: previewGlobalAffixes
                )
            }
            .padding()
            .frame(width: 500)
        }
    }

    @ViewBuilder
    private func variableMenu(for field: Binding<TemplateField>) -> some View {
        let fieldID = field.wrappedValue.id
        Menu {
            ForEach(VariableCatalog.grouped, id: \.category) { group in
                Menu(group.category) {
                    ForEach(group.items) { variable in
                        Button(variable.variable) {
                            insertVariable(variable.variable, into: field)
                        }
                        .help(variable.description)
                        .disabled(
                            variable.variable == VoiceMemoTranscriptVariablePolicy.token
                                && !VoiceMemoTranscriptVariablePolicy.isCompatible(
                                    templateFieldKey: field.wrappedValue.fieldKey
                                )
                        )
                    }
                }
            }
        } label: {
            Image(systemName: "curlybraces")
                .font(.caption)
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel("Insert variable into \(TemplateField.label(for: field.wrappedValue.fieldKey))")
        .help("Insert a metadata variable")
        .frame(width: 24)
        .onTapGesture {
            activeFieldID = fieldID
            if focusedTemplateValueFieldID == fieldID,
               let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
                fieldSelections[fieldID] = editor.selectedRange()
            }
        }
    }

    private func insertVariable(_ variable: String, into field: Binding<TemplateField>) {
        let fieldID = field.wrappedValue.id
        activeFieldID = fieldID
        let current = field.wrappedValue.templateValue
        if focusedTemplateValueFieldID == fieldID,
           let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
            fieldSelections[fieldID] = editor.selectedRange()
        }
        let selection = clampedSelection(
            fieldSelections[fieldID] ?? NSRange(location: current.utf16.count, length: 0),
            maxLength: current.utf16.count
        )
        let (updated, newSelection) = insertText(variable, into: current, selection: selection)
        field.wrappedValue.templateValue = updated
        fieldSelections[fieldID] = newSelection
        if focusedTemplateValueFieldID == fieldID {
            applyEditorSelection(newSelection, expectedText: updated, for: fieldID)
        }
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
}
