import Foundation

extension ColorLabelNames {
    /// The MCP helper only reads labels and runs in its own process, without the app's
    /// settings, so it always uses the default (Photo Mechanic) names. Reading still
    /// recognizes both Photo Mechanic and Bridge names.
    nonisolated static func storedNames() -> [String: String]? { nil }
}
