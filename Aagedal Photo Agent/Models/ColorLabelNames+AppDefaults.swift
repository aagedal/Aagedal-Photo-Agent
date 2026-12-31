import Foundation

extension ColorLabelNames {
    /// The names chosen in Settings › Metadata › Color Labels, if any.
    nonisolated static func storedNames() -> [String: String]? {
        AppDefaults.store.dictionary(forKey: UserDefaultsKeys.colorLabelNames) as? [String: String]
    }

    @discardableResult
    nonisolated static func save(_ names: [ColorLabel: String]) -> Bool {
        save(names, in: AppDefaults.store)
    }
}
