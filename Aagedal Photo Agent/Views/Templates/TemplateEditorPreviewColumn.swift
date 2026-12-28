import SwiftUI

/// Right-hand live preview column for `TemplateEditorView`.
/// Shows what applying the template currently being edited will produce on a realistic
/// (and editable) example photo, using the user's real Variable Settings (list separators,
/// global conditional affixes, per-field overrides, and structured person titles).
struct TemplateEditorPreviewColumn: View {
    let template: MetadataTemplate
    let activeFieldID: UUID?
    let globalAffixes: [VariableAffixRule]
    let personTitles: [String: String]
    let listSeparators: VariableListSeparatorSettings
    let defaultInitials: String

    @State private var selectedPreset: TemplatePreviewSamplePreset = .typical
    @State private var sampleInput: TemplatePreviewSampleInput
    @State private var applyMode: TemplateApplyMode = .replace
    @State private var previewResolvedVariables = true
    @State private var isEditingSampleInput = false

    init(
        template: MetadataTemplate,
        activeFieldID: UUID?,
        globalAffixes: [VariableAffixRule],
        personTitles: [String: String],
        listSeparators: VariableListSeparatorSettings,
        defaultInitials: String
    ) {
        self.template = template
        self.activeFieldID = activeFieldID
        self.globalAffixes = globalAffixes
        self.personTitles = personTitles
        self.listSeparators = listSeparators
        self.defaultInitials = defaultInitials
        self._sampleInput = State(initialValue: TemplatePreviewSamplePreset.typical.makeInput(defaultInitials: defaultInitials))
    }

    private var effectiveResolveVariables: Bool {
        template.processInstantly ? true : previewResolvedVariables
    }

    private var isSampleModifiedFromPreset: Bool {
        sampleInput != selectedPreset.makeInput(defaultInitials: defaultInitials)
    }

    private var results: [TemplatePreviewFieldResult] {
        TemplatePreviewEvaluator.evaluate(
            template: template,
            sample: sampleInput,
            mode: applyMode,
            resolveVariables: effectiveResolveVariables,
            globalAffixes: globalAffixes,
            personTitles: personTitles,
            listSeparators: listSeparators
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            previewHeader

            if !template.processInstantly {
                HStack(spacing: 8) {
                    Toggle("Preview resolved variables", isOn: $previewResolvedVariables)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.caption)
                    Spacer()
                    Text("Runs on Process Variables")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            sampleInputBar

            if isEditingSampleInput {
                sampleInputEditor
            }

            Divider()

            previewResultsList
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("templateEditor.previewColumn")
    }

    // MARK: - Header

    private var previewHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Label("Preview", systemImage: "eye")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(modeHintText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Picker("Apply Mode", selection: $applyMode) {
                Text("Replace").tag(TemplateApplyMode.replace)
                Text("Fill Empty").tag(TemplateApplyMode.fillEmpty)
                Text("Append").tag(TemplateApplyMode.append)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(maxWidth: .infinity)
            .accessibilityLabel("Preview Apply Mode")
            .help("Preview how this template behaves when applied with Replace (Return), Fill Empty (Option-Return), or Append (Shift-Return)")
        }
    }

    private var modeHintText: String {
        switch applyMode {
        case .replace: "Return"
        case .fillEmpty: "⌥Return"
        case .append: "⇧Return"
        }
    }

    // MARK: - Sample Input Bar & Editor

    private var sampleInputBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("Example")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .fixedSize()

                Picker("Example Photo", selection: $selectedPreset) {
                    ForEach(TemplatePreviewSamplePreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: 165)
                .accessibilityLabel("Example Photo Preset")
                .onChange(of: selectedPreset) { _, newPreset in
                    sampleInput = newPreset.makeInput(defaultInitials: defaultInitials)
                }

                Spacer(minLength: 4)

                if isSampleModifiedFromPreset {
                    Button("Reset") {
                        sampleInput = selectedPreset.makeInput(defaultInitials: defaultInitials)
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .help("Reset example input to the selected preset")
                }

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isEditingSampleInput.toggle()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(isEditingSampleInput ? "Hide Input" : "Edit Input")
                        Image(systemName: isEditingSampleInput ? "chevron.up" : "chevron.down")
                            .font(.caption2)
                    }
                    .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .fixedSize()
                .accessibilityIdentifier("templateEditor.toggleSampleInput")
            }

            if !isEditingSampleInput {
                Text(sampleInput.compactSummary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(selectedPreset.shortDescription)
            }
        }
    }

    private var sampleInputEditor: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    compactField("Filename", text: $sampleInput.filename, prompt: "IMG_4023.ARW")
                    compactField("Initials", text: $sampleInput.initials, prompt: "TA")
                        .frame(width: 66)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Seq #")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        TextField("1", value: $sampleInput.sequenceIndex, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .frame(width: 52)
                            .accessibilityLabel("Example Sequence Number")
                    }
                }

                compactField("Person Shown", text: $sampleInput.personShown, prompt: "Comma-separated names")
                compactField("Keywords", text: $sampleInput.keywords, prompt: "Comma-separated keywords")

                HStack(spacing: 8) {
                    compactField("City", text: $sampleInput.city, prompt: "Oslo")
                    compactField("Country", text: $sampleInput.country, prompt: "Norway")
                }

                HStack(spacing: 8) {
                    compactField("Sublocation", text: $sampleInput.sublocation, prompt: "City Hall")
                    compactField("Event", text: $sampleInput.event, prompt: "Press Conference")
                }

                HStack(spacing: 8) {
                    compactField("Date Created", text: $sampleInput.dateCreated, prompt: "2026-03-15")
                    compactField("Capture Date", text: $sampleInput.captureDate, prompt: "2026:03:15 14:30:45")
                }

                compactField("Existing Headline", text: $sampleInput.title, prompt: "Optional pre-existing headline")
                compactField("Existing Description", text: $sampleInput.description, prompt: "Optional pre-existing description")

                HStack(spacing: 8) {
                    compactField("Voice Memo", text: $sampleInput.voiceMemoTranscript, prompt: "Sample transcript")
                    compactField("Number", text: $sampleInput.sportsNumber, prompt: "9")
                        .frame(width: 68)
                }

                HStack(spacing: 8) {
                    Toggle("GPS", isOn: $sampleInput.hasGPS)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.caption)
                    if sampleInput.hasGPS {
                        TextField("GPS City", text: $sampleInput.gpsCity)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .accessibilityLabel("Example GPS City")
                        TextField("GPS Country", text: $sampleInput.gpsCountry)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .accessibilityLabel("Example GPS Country")
                    }
                }
            }
            .padding(10)
        }
        .frame(maxHeight: 220)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func compactField(_ label: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            TextField("", text: text, prompt: Text(prompt))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .accessibilityLabel("Example \(label)")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Results List

    @ViewBuilder
    private var previewResultsList: some View {
        if results.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.title2)
                    .foregroundStyle(.tertiary)
                Text("No fields yet")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                Text("Add fields on the left to preview how this template formats an example photo.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 240)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.vertical, 24)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(results) { result in
                        previewCard(for: result)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func previewCard(for result: TemplatePreviewFieldResult) -> some View {
        let isFocusedField = activeFieldID == result.id
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(result.fieldLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isFocusedField ? Color.accentColor : Color.secondary)

                if result.wasSkippedByFillEmpty {
                    statusCapsule("Kept existing", foreground: .secondary, background: Color.primary.opacity(0.07))
                } else if result.wasCleared {
                    statusCapsule("Cleared", foreground: .orange, background: Color.orange.opacity(0.14))
                } else if result.usesCustomAffixes {
                    statusCapsule("Custom affixes", foreground: .accentColor, background: Color.accentColor.opacity(0.12))
                }

                Spacer()

                if result.hasIncompatibleVoiceMemoToken {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .help("Voice-memo transcript can only be used in free-text fields (Headline, Description, Extended Description, Instructions).")
                } else if !result.unrecognizedTokens.isEmpty {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .help("Unrecognized variable token will be written as literal text: \(result.unrecognizedTokens.joined(separator: ", "))")
                }
            }

            if result.displayText.isEmpty {
                Text("Empty")
                    .font(.callout)
                    .italic()
                    .foregroundStyle(.tertiary)
            } else {
                Text(highlightedAttributedText(for: result))
                    .font(.callout)
                    .foregroundStyle(result.wasSkippedByFillEmpty ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !result.emptyVariableTokens.isEmpty && effectiveResolveVariables && !result.wasSkippedByFillEmpty {
                let uniqueEmpty = Array(NSOrderedSet(array: result.emptyVariableTokens).compactMap { $0 as? String })
                let isProseField = MetadataVariableProvenance.affixFieldKeys.contains(result.fieldKey)
                Text(
                    isProseField
                        ? "Empty in sample: \(uniqueEmpty.joined(separator: ", ")) (conditional prefix/suffix omitted)"
                        : "Empty in sample: \(uniqueEmpty.joined(separator: ", "))"
                )
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            }

            if shouldShowBeforeLine(for: result) {
                HStack(alignment: .top, spacing: 4) {
                    Text("Before:")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.tertiary)
                    Text(result.beforeText)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    isFocusedField ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.08),
                    lineWidth: isFocusedField ? 1.5 : 1
                )
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("templateEditor.previewField.\(result.fieldKey)")
    }

    private func shouldShowBeforeLine(for result: TemplatePreviewFieldResult) -> Bool {
        guard !result.beforeText.isEmpty else { return false }
        if result.wasCleared { return true }
        if applyMode == .append && !result.isUnchanged { return true }
        return false
    }

    private func statusCapsule(_ title: String, foreground: Color, background: Color) -> some View {
        Text(title)
            .font(.caption2.weight(.medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(background, in: Capsule())
    }

    /// Builds an `AttributedString` highlighting resolved variable spans (including conditional
    /// prefixes/suffixes) with a subtle accent tint so the user can see which characters came from
    /// template variables versus literal text.
    private func highlightedAttributedText(for result: TemplatePreviewFieldResult) -> AttributedString {
        var attributed = AttributedString(result.displayText)
        guard effectiveResolveVariables,
              !result.wasSkippedByFillEmpty,
              result.displayText == result.resolvedText,
              !result.spans.isEmpty else {
            return attributed
        }
        let source = result.displayText
        for span in result.spans where !span.isEmptyAnchor {
            guard let stringRange = Range(span.range, in: source),
                  let lower = AttributedString.Index(stringRange.lowerBound, within: attributed),
                  let upper = AttributedString.Index(stringRange.upperBound, within: attributed),
                  lower < upper else {
                continue
            }
            attributed[lower..<upper].backgroundColor = Color.accentColor.opacity(0.14)
        }
        return attributed
    }
}
