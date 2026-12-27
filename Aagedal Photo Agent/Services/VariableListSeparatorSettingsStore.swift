import Foundation

/// Persists `VariableListSeparatorSettings` in `AppDefaults.store` and notifies observers
/// (such as live variable provenance staleness checks) whenever separators change.
nonisolated enum VariableListSeparatorSettingsStore {
    static let settingsDidChangeNotification = Notification.Name(
        "com.aagedal.photo-agent.variable-list-separators-changed"
    )

    static func load(from store: UserDefaults = AppDefaults.store) -> VariableListSeparatorSettings {
        guard let data = store.data(forKey: UserDefaultsKeys.variableListSeparators) else {
            return .default
        }
        return (try? JSONDecoder().decode(VariableListSeparatorSettings.self, from: data)) ?? .default
    }

    static func save(_ settings: VariableListSeparatorSettings, to store: UserDefaults = AppDefaults.store) {
        if settings.isDefault {
            store.removeObject(forKey: UserDefaultsKeys.variableListSeparators)
        } else if let data = try? JSONEncoder().encode(settings) {
            store.set(data, forKey: UserDefaultsKeys.variableListSeparators)
        }
        NotificationCenter.default.post(name: settingsDidChangeNotification, object: nil)
    }
}
