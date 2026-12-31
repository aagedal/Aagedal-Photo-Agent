import Foundation

enum MultiSelectFieldMode: String, CaseIterable, Sendable {
    case overwrite
    case add

    var displayName: String {
        switch self {
        case .overwrite: return String(localized: "Overwrite")
        case .add: return String(localized: "Add", comment: "Multi-select field mode: append to existing values")
        }
    }
}
