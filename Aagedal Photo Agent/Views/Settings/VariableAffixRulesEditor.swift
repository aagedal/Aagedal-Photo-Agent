import SwiftUI

/// Reusable editor for per-variable conditional non-empty prefixes and suffixes.
/// Used both in Settings → Metadata → Variables (global defaults) and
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

    private var additionalCatalogGroups: [(category: String, tokens: [String])] {
        let existing = Set(rules.map(\.canonicalToken))
        let suggested = Set(VariableAffixSettingsStore.suggestedTokens.map(VariableAffixRule.canonicalToken))
        return VariableCatalog.grouped.compactMap { group in
            let tokens = group.items
                .map(\.variable)
                .filter { token in
                    let canonical = VariableAffixRule.canonicalToken(token)
                    return !existing.contains(canonical) && !suggested.contains(canonical)
                }
            return tokens.isEmpty ? nil : (group.category, tokens)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(
                isOverrideMode
                    ? "Override global conditional prefixes/suffixes for this template field. Uncheck a rule to suppress the global rule here."
                    : "Added around a variable in Description and Extended Description only when the variable resolves to a non-empty value."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if rules.isEmpty {
                Text(
                    isOverrideMode
                        ? "No field-specific overrides. Global Variable rules apply."
                        : "No conditional prefixes or suffixes configured."
                )
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.vertical, 2)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    // Column headers aligned cleanly with the row controls below.
                    HStack(spacing: 8) {
                        Spacer()
                            .frame(width: 18)
                        Text("Variable")
                            .frame(width: 136, alignment: .leading)
                        Text("Prefix")
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("Suffix")
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Spacer()
                            .frame(width: 18)
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)

                    ForEach($rules.identifiedElements(), id: \.wrappedValue.id) { $rule in
                        ruleRow($rule)
                    }
                }
            }

            HStack(spacing: 10) {
                Menu {
                    if !availableSuggestedTokens.isEmpty {
                        Section("Common Variables") {
                            ForEach(availableSuggestedTokens, id: \.self) { token in
                                Button(token) {
                                    addRule(token: token)
                                }
                            }
                        }
                    }
                    if !additionalCatalogGroups.isEmpty {
                        Divider()
                        Menu("More Variables") {
                            ForEach(additionalCatalogGroups, id: \.category) { group in
                                Menu(group.category) {
                                    ForEach(group.tokens, id: \.self) { token in
                                        Button(token) {
                                            addRule(token: token)
                                        }
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    Label(isOverrideMode ? "Add Override" : "Add Variable Rule", systemImage: "plus")
                        .font(.caption)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(availableSuggestedTokens.isEmpty && additionalCatalogGroups.isEmpty)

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
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                Toggle("", isOn: rule.isEnabled)
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .frame(width: 18)
                    .help(rule.wrappedValue.isEnabled
                          ? "Rule enabled"
                          : (isOverrideMode ? "Rule disabled (suppresses global rule)" : "Rule disabled"))
                    .onChange(of: rule.wrappedValue.isEnabled) { _, _ in onChanged?() }

                Text(rule.wrappedValue.variableToken)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(rule.wrappedValue.isEnabled ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .frame(width: 136, alignment: .leading)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                    .help(rule.wrappedValue.variableToken)

                TextField("", text: rule.prefix, prompt: Text("Prefix"))
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout)
                    .frame(maxWidth: .infinity)
                    .disabled(!rule.wrappedValue.isEnabled)
                    .help("Inserted before the variable value when non-empty (spaces preserved)")
                    .onChange(of: rule.wrappedValue.prefix) { _, _ in onChanged?() }

                TextField("", text: rule.suffix, prompt: Text("Suffix"))
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout)
                    .frame(maxWidth: .infinity)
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
                .frame(width: 18)
                .help("Remove rule")
                .accessibilityLabel("Remove affix rule for \(rule.wrappedValue.variableToken)")
            }

            if rule.wrappedValue.isEnabled, rule.wrappedValue.hasAnyAffix {
                let sample = Self.sampleValue(for: rule.wrappedValue.variableToken)
                HStack(spacing: 4) {
                    Text("Preview:")
                        .foregroundStyle(.tertiary)
                    Text(verbatim: "\(rule.wrappedValue.prefix)\(sample)\(rule.wrappedValue.suffix)")
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 3))
                }
                .font(.caption2)
                .padding(.leading, 26)
            } else if isOverrideMode && !rule.wrappedValue.isEnabled {
                Text("Global prefix/suffix suppressed for \(rule.wrappedValue.variableToken) in this field.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 26)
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

    private static var sampleTeam1: String {
        String(localized: "Norway", comment: "Example value shown in the conditional prefix/suffix preview")
    }

    private static var sampleTeam2: String {
        String(localized: "Denmark", comment: "Example value shown in the conditional prefix/suffix preview")
    }

    private static func sampleValue(for token: String) -> String {
        switch VariableAffixRule.canonicalToken(token) {
        case "{persons}": return "Ada Nilsen"
        case "{persons:title}": return "statsminister"
        case "{persons:titleFirst}": return "statsminister Jonas Gahr Støre"
        case "{persons:titleAfter}": return "Jonas Gahr Støre, statsminister"
        case "{field:city}", "{gps:city}": return "Oslo"
        case "{field:country}", "{gps:country}": return String(localized: "Norway", comment: "Example value shown in the conditional prefix/suffix preview")
        case "{field:event}": return String(localized: "Press Conference", comment: "Example value shown in the conditional prefix/suffix preview")
        case "{voiceMemoTranscript}": return String(localized: "Mayor opens the new library.", comment: "Example value shown in the conditional prefix/suffix preview")
        case "(number)": return "9"
        case SportsMatchVariables.team1Token: return sampleTeam1
        case SportsMatchVariables.team2Token: return sampleTeam2
        case SportsMatchVariables.matchToken: return "\(sampleTeam1) – \(sampleTeam2)"
        case SportsMatchVariables.categoryToken: return TeamCategory.women.metadataWord(languageCode: nil)
        case EventCaptionVariables.eventToken: return "Amanda 2027"
        case EventCaptionVariables.venueToken: return "Haugesund"
        case EventCaptionVariables.guestRoleToken: return String(localized: "Nominee", comment: "Example value shown in the conditional prefix/suffix preview")
        case EventCaptionVariables.guestAffiliationToken: return "Film X"
        case "{keywords}": return String(localized: "news, politics", comment: "Example value shown in the conditional prefix/suffix preview")
        case "{filename}": return "IMG_4023"
        default: return String(localized: "Value", comment: "Example value shown in the conditional prefix/suffix preview")
        }
    }
}
