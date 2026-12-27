import SwiftUI

/// Reusable editor for per-variable conditional non-empty prefixes and suffixes.
/// Used both in Settings → Metadata → Variable Processing (global defaults) and
/// optionally per-field inside TemplateEditorView (Description / Extended Description overrides).
struct VariableAffixRulesEditor: View {
    @Binding var rules: [VariableAffixRule]
    var isOverrideMode: Bool = false
    var globalRules: [VariableAffixRule] = []
    var onChanged: (() -> Void)? = nil

    private var availableSuggestedTokens: [String] {
        let existing = Set(rules.map(\.canonicalToken))
        return VariableAffixSettingsStore.suggestedTokens.filter {
            !existing.contains(VariableAffixRule.canonicalToken($0))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(
                isOverrideMode
                    ? "Override global conditional prefixes/suffixes for this template field. Disable a rule here to suppress a global rule."
                    : "Added around a variable in Description and Extended Description only when the variable resolves to a non-empty value."
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            if rules.isEmpty {
                Text(
                    isOverrideMode
                        ? "No field-specific overrides. Global Variable Processing rules apply."
                        : "No conditional prefixes or suffixes configured."
                )
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.vertical, 2)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach($rules) { $rule in
                        ruleRow($rule)
                    }
                }
            }

            HStack(spacing: 8) {
                Menu {
                    ForEach(availableSuggestedTokens, id: \.self) { token in
                        Button(token) {
                            addRule(token: token)
                        }
                    }
                    if !availableSuggestedTokens.isEmpty {
                        Divider()
                    }
                    Button("Custom variable…") {
                        addRule(token: "{persons}")
                    }
                } label: {
                    Label(isOverrideMode ? "Add Override" : "Add Variable Rule", systemImage: "plus")
                        .font(.caption)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                if isOverrideMode, !globalRules.isEmpty {
                    Menu("Suppress Global Rule") {
                        let existing = Set(rules.map(\.canonicalToken))
                        let suppressible = globalRules.filter { $0.isEnabled && !existing.contains($0.canonicalToken) }
                        if suppressible.isEmpty {
                            Text("All global rules are already overridden")
                        } else {
                            ForEach(suppressible) { global in
                                Button("Disable \(global.variableToken)") {
                                    rules.append(
                                        VariableAffixRule(
                                            variableToken: global.variableToken,
                                            prefix: "",
                                            suffix: "",
                                            isEnabled: false
                                        )
                                    )
                                    onChanged?()
                                }
                            }
                        }
                    }
                    .font(.caption)
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
        }
    }

    @ViewBuilder
    private func ruleRow(_ rule: Binding<VariableAffixRule>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Toggle("", isOn: rule.isEnabled)
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .help(rule.wrappedValue.isEnabled ? "Rule enabled" : "Rule disabled (suppresses global rule in override mode)")
                    .onChange(of: rule.wrappedValue.isEnabled) { _, _ in onChanged?() }

                TextField("{persons}", text: rule.variableToken)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .frame(width: 135)
                    .help("Variable token (e.g. {persons}, {field:city}, {field:country})")
                    .onChange(of: rule.wrappedValue.variableToken) { _, _ in onChanged?() }

                TextField("Prefix", text: rule.prefix)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .frame(minWidth: 90)
                    .disabled(!rule.wrappedValue.isEnabled)
                    .help("Inserted before the variable value when non-empty (spaces preserved)")
                    .onChange(of: rule.wrappedValue.prefix) { _, _ in onChanged?() }

                TextField("Suffix", text: rule.suffix)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .frame(minWidth: 65)
                    .disabled(!rule.wrappedValue.isEnabled)
                    .help("Inserted after the variable value when non-empty (spaces preserved)")
                    .onChange(of: rule.wrappedValue.suffix) { _, _ in onChanged?() }

                Button {
                    let targetID = rule.wrappedValue.id
                    rules.removeAll { $0.id == targetID }
                    onChanged?()
                } label: {
                    Image(systemName: "minus.circle")
                        .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
                .help("Remove rule")
                .accessibilityLabel("Remove affix rule for \(rule.wrappedValue.variableToken)")
            }

            if rule.wrappedValue.isEnabled, rule.wrappedValue.hasAnyAffix {
                let sample = Self.sampleValue(for: rule.wrappedValue.variableToken)
                HStack(spacing: 4) {
                    Text("Preview:")
                        .foregroundStyle(.tertiary)
                    Text("\(rule.wrappedValue.prefix)\(sample)\(rule.wrappedValue.suffix)")
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 3))
                }
                .font(.caption2)
                .padding(.leading, 22)
            } else if isOverrideMode && !rule.wrappedValue.isEnabled {
                Text("Global prefix/suffix suppressed for \(rule.wrappedValue.variableToken) in this field.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 22)
            }
        }
    }

    private func addRule(token: String) {
        let defaultPrefix: String
        let defaultSuffix: String
        switch VariableAffixRule.canonicalToken(token) {
        case "{field:city}", "{field:country}", "{gps:city}", "{gps:country}":
            defaultPrefix = ""
            defaultSuffix = ", "
        default:
            defaultPrefix = ""
            defaultSuffix = ""
        }
        rules.append(
            VariableAffixRule(
                variableToken: token,
                prefix: defaultPrefix,
                suffix: defaultSuffix,
                isEnabled: true
            )
        )
        onChanged?()
    }

    private static func sampleValue(for token: String) -> String {
        switch VariableAffixRule.canonicalToken(token) {
        case "{persons}": return "Ada Nilsen"
        case "{field:city}", "{gps:city}": return "Oslo"
        case "{field:country}", "{gps:country}": return "Norway"
        case "{field:event}": return "Press Conference"
        case "{voiceMemoTranscript}": return "Mayor opens the new library."
        case "(number)": return "9"
        case "{keywords}": return "news, politics"
        case "{filename}": return "IMG_4023"
        default: return "Value"
        }
    }
}
