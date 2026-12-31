import Foundation

/// The text written to the XMP Label field for each colour label.
///
/// Photo Mechanic writes the colour names ("Red", "Yellow", …) and Adobe Bridge writes
/// "Select", "Second", "Approved", "Review" and "To Do" for the first five; both use
/// "Cyan", "Brown" and "Trash" for the rest. Like Bridge, every name can be changed in
/// Settings. Reading always recognizes both apps' names as well as the custom ones.
nonisolated enum ColorLabelNamePreset: String, CaseIterable, Identifiable, Sendable {
    case photoMechanic
    case bridge

    static let `default`: ColorLabelNamePreset = .photoMechanic

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .photoMechanic: "Photo Mechanic"
        case .bridge: "Adobe Bridge"
        }
    }

    /// Persisted interoperability values; never localized.
    func name(for label: ColorLabel) -> String? {
        switch label {
        case .none: nil
        case .red: self == .bridge ? "Select" : "Red"
        case .yellow: self == .bridge ? "Second" : "Yellow"
        case .green: self == .bridge ? "Approved" : "Green"
        case .blue: self == .bridge ? "Review" : "Blue"
        case .purple: self == .bridge ? "To Do" : "Purple"
        case .cyan: "Cyan"
        case .brown: "Brown"
        case .trash: "Trash"
        }
    }

    var names: [ColorLabel: String] {
        Dictionary(uniqueKeysWithValues: ColorLabelNames.namedLabels.compactMap { label in
            name(for: label).map { (label, $0) }
        })
    }
}

nonisolated enum ColorLabelNames {
    /// The labels that carry a name, in Photo Mechanic's colour-class order.
    static let namedLabels: [ColorLabel] = ColorLabel.allCases.filter { $0 != .none }

    static let maximumLength = 64

    /// The names currently written, falling back to the default preset for any label
    /// without a valid stored name. `storedNames()` is defined per target: the app reads
    /// its settings, and the MCP helper (which never writes labels) uses the defaults.
    static func current() -> [ColorLabel: String] {
        resolved(stored: storedNames())
    }

    static func current(in defaults: UserDefaults) -> [ColorLabel: String] {
        resolved(stored: defaults.dictionary(forKey: UserDefaultsKeys.colorLabelNames) as? [String: String])
    }

    static func name(for label: ColorLabel) -> String? {
        guard label != .none else { return nil }
        return current()[label]
    }

    static func name(for label: ColorLabel, in defaults: UserDefaults) -> String? {
        guard label != .none else { return nil }
        return current(in: defaults)[label]
    }

    /// Stores the names. Invalid sets are refused, so a half-typed field can never reach a file.
    @discardableResult
    static func save(_ names: [ColorLabel: String], in defaults: UserDefaults) -> Bool {
        guard validationProblem(names) == nil else { return false }
        let cleaned = names.mapValues(clean)
        if cleaned == ColorLabelNamePreset.default.names {
            defaults.removeObject(forKey: UserDefaultsKeys.colorLabelNames)
        } else {
            defaults.set(
                Dictionary(uniqueKeysWithValues: cleaned.map { ($0.key.rawValue, $0.value) }),
                forKey: UserDefaultsKeys.colorLabelNames
            )
        }
        return true
    }

    /// The preset these names match exactly, or nil for a custom set.
    static func matchingPreset(_ names: [ColorLabel: String]) -> ColorLabelNamePreset? {
        let cleaned = names.mapValues(clean)
        return ColorLabelNamePreset.allCases.first { $0.names == cleaned }
    }

    enum ValidationProblem: Equatable, Sendable {
        case empty(ColorLabel)
        case tooLong(ColorLabel)
        case duplicate(ColorLabel, ColorLabel)

        var message: String {
            switch self {
            case let .empty(label):
                String(localized: "Enter a name for \(label.displayName).")
            case let .tooLong(label):
                String(localized: "The name for \(label.displayName) is too long.")
            case let .duplicate(first, second):
                String(localized: "\(first.displayName) and \(second.displayName) can't use the same name.")
            }
        }
    }

    static func validationProblem(_ names: [ColorLabel: String]) -> ValidationProblem? {
        var seen: [String: ColorLabel] = [:]
        for label in namedLabels {
            let name = clean(names[label] ?? "")
            guard !name.isEmpty else { return .empty(label) }
            guard name.count <= maximumLength,
                  !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return .tooLong(label)
            }
            let key = ColorLabel.normalizedLabelKey(name)
            guard !key.isEmpty else { return .empty(label) }
            if let other = seen[key] { return .duplicate(other, label) }
            seen[key] = label
        }
        return nil
    }

    static func resolved(stored: [String: String]?) -> [ColorLabel: String] {
        let defaults = ColorLabelNamePreset.default.names
        guard let stored else { return defaults }
        var names = defaults
        for label in namedLabels {
            if let value = stored[label.rawValue] { names[label] = clean(value) }
        }
        // A tampered or partial store must never write an empty or ambiguous label.
        return validationProblem(names) == nil ? names : defaults
    }

    private static func clean(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
