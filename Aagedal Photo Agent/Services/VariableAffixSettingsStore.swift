import Foundation

/// Persists global per-variable conditional prefix/suffix rules in `AppDefaults.store`.
nonisolated enum VariableAffixSettingsStore {
    static let rulesDidChangeNotification = Notification.Name("com.aagedal.photo-agent.variable-affix-rules-changed")

    /// Common variables offered in quick pickers when adding a new affix rule.
    static let suggestedTokens: [String] = [
        "{persons}",
        "{persons:title}",
        "{persons:titleFirst}",
        "{persons:titleAfter}",
        "{field:city}",
        "{field:country}",
        "{field:sublocation}",
        "{field:provinceState}",
        "{field:event}",
        "{field:title}",
        "{gps:city}",
        "{gps:country}",
        "{gps}",
        "{voiceMemoTranscript}",
        "(number)",
        "{match}",
        "{team1}",
        "{team2}",
        "{teamCategory}",
        "{event}",
        "{eventVenue}",
        "{guestRole}",
        "{guestAffiliation}",
        "{keywords}",
        "{date}",
        "{dateCreated}",
        "{dateCaptured}",
        "{filename}",
        "{initials}",
    ]

    static func loadRules(from store: UserDefaults = AppDefaults.store) -> [VariableAffixRule] {
        guard let data = store.data(forKey: UserDefaultsKeys.variableAffixRules) else {
            return []
        }
        return (try? JSONDecoder().decode([VariableAffixRule].self, from: data)) ?? []
    }

    static func saveRules(_ rules: [VariableAffixRule], to store: UserDefaults = AppDefaults.store) {
        if rules.isEmpty {
            store.removeObject(forKey: UserDefaultsKeys.variableAffixRules)
        } else if let data = try? JSONEncoder().encode(rules) {
            store.set(data, forKey: UserDefaultsKeys.variableAffixRules)
        }
        NotificationCenter.default.post(name: rulesDidChangeNotification, object: nil)
    }

    /// Resolves the effective conditional prefix/suffix for a token.
    /// Per-field/template overrides take precedence over global Settings rules, including when
    /// an override is disabled (which explicitly suppresses a global rule for that field).
    static func effectiveAffixes(
        for token: String,
        overrides: [VariableAffixRule]? = nil,
        globalRules: [VariableAffixRule]
    ) -> (prefix: String, suffix: String, isCustom: Bool) {
        let canonical = VariableAffixRule.canonicalToken(token)
        if let overrides,
           let match = overrides.first(where: { $0.canonicalToken == canonical }) {
            if match.isEnabled {
                return (match.prefix, match.suffix, true)
            } else {
                return ("", "", true)
            }
        }
        if let match = globalRules.first(where: { $0.isEnabled && $0.canonicalToken == canonical }) {
            return (match.prefix, match.suffix, false)
        }
        return ("", "", false)
    }
}
