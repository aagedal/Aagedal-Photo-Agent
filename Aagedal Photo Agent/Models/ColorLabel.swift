import Foundation
import SwiftUI
import AppKit

nonisolated enum ColorLabel: String, Codable, CaseIterable, Sendable {
    case none = ""
    case red = "Red"
    case yellow = "Yellow"
    case green = "Green"
    case blue = "Blue"
    case purple = "Purple"
    case cyan = "Cyan"
    case brown = "Brown"
    case trash = "Trash"

    var color: Color? {
        switch self {
        case .none: return nil
        case .red: return .red
        case .yellow: return .yellow
        case .green: return .green
        case .blue: return .blue
        case .purple: return .purple
        case .cyan: return .cyan
        case .brown: return .brown
        case .trash: return .gray
        }
    }

    var nsColor: NSColor? {
        switch self {
        case .none: return nil
        case .red: return .systemRed
        case .yellow: return .systemYellow
        case .green: return .systemGreen
        case .blue: return .systemBlue
        case .purple: return .systemPurple
        case .cyan: return .systemTeal
        case .brown: return .systemBrown
        case .trash: return .systemGray
        }
    }

    var displayName: String {
        switch self {
        case .none: return String(localized: "None", comment: "Color label: no label")
        case .red: return String(localized: "Red", comment: "Color label")
        case .yellow: return String(localized: "Yellow", comment: "Color label")
        case .green: return String(localized: "Green", comment: "Color label")
        case .blue: return String(localized: "Blue", comment: "Color label")
        case .purple: return String(localized: "Purple", comment: "Color label")
        case .cyan: return String(localized: "Cyan", comment: "Color label")
        case .brown: return String(localized: "Brown", comment: "Color label")
        case .trash: return String(localized: "Trash", comment: "Color label")
        }
    }

    /// XMP label value to write for interoperability: Photo Mechanic's colour names by
    /// default, or the names chosen in Settings › Metadata › Color Labels.
    var xmpLabelValue: String? {
        ColorLabelNames.name(for: self)
    }

    /// Index for keyboard shortcuts (Option+0 through Option+8 in menus, Cmd+Option in full screen)
    var shortcutIndex: Int? {
        switch self {
        case .none: return 0
        case .red: return 1
        case .yellow: return 2
        case .green: return 3
        case .blue: return 4
        case .purple: return 5
        case .cyan: return 6
        case .brown: return 7
        case .trash: return 8
        }
    }

    static func fromShortcutIndex(_ index: Int) -> ColorLabel? {
        allCases.first { $0.shortcutIndex == index }
    }

    /// Map an XMP label string to a ColorLabel for UI display.
    static func fromMetadataLabel(_ value: String?) -> ColorLabel {
        fromMetadataLabel(value, names: ColorLabelNames.current())
    }

    /// `fromMetadataLabel` against an explicit set of written names (tests, Settings preview).
    static func fromMetadataLabel(_ value: String?, names: [ColorLabel: String]) -> ColorLabel {
        mappedLabel(from: value, names: names) ?? .none
    }

    /// Normalize a label string to the canonical value we write, preserving unknown labels.
    static func canonicalMetadataLabel(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let names = ColorLabelNames.current()
        if let mapped = mappedLabel(from: trimmed, names: names) {
            return mapped == .none ? nil : names[mapped]
        }
        return trimmed
    }

    private static func mappedLabel(from value: String?, names: [ColorLabel: String]) -> ColorLabel? {
        guard let value else { return nil }
        let normalized = normalizedLabelKey(value)
        guard !normalized.isEmpty else { return ColorLabel.none }
        // The user's own names win over the built-in Photo Mechanic and Bridge aliases,
        // as in Bridge, where a renamed label only matches its new text.
        for (label, name) in names where normalizedLabelKey(name) == normalized {
            return label
        }
        return labelAliases[normalized]
    }

    /// Case-, space-, hyphen- and underscore-insensitive key used to match label text.
    static func normalizedLabelKey(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        // Same result as removing `[\s\-_]+`, without compiling a regex for every
        // photo of a folder load.
        return String(lowered.filter { !$0.isWhitespace && $0 != "-" && $0 != "_" })
    }

    private static let labelAliases: [String: ColorLabel] = [
        "red": .red,
        "select": .red,
        "yellow": .yellow,
        "second": .yellow,
        "green": .green,
        "approved": .green,
        "blue": .blue,
        "review": .blue,
        "purple": .purple,
        "todo": .purple,
        "orange": ColorLabel.none,
        "cyan": .cyan,
        "aqua": .cyan,
        "teal": .cyan,
        "brown": .brown,
        "trash": .trash,
        // Photo Mechanic's older "Winner … Extras" colour class names, in class order.
        "winner": .red,
        "winneralt": .yellow,
        "superior": .green,
        "superioralt": .blue,
        "typical": .purple,
        "typicalalt": .cyan,
        "extras": .brown,
        "gray": .trash,
        "grey": .trash,
        "darkgray": .trash,
        "darkgrey": .trash,
        "none": .none,
        "nolabel": .none,
        "white": .none,
        "whitelabel": .none
    ]
}
