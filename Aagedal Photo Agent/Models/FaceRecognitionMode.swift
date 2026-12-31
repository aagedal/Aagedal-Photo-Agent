import Foundation

/// Defines the algorithm used for face recognition and clustering.
nonisolated enum FaceRecognitionMode: String, Codable, CaseIterable, Sendable {
    /// Apple Vision VNFeaturePrint (current default behavior)
    case visionFeaturePrint = "vision"
    /// Combined face and torso/clothing features for red carpet scenarios
    case faceAndClothing = "faceClothing"

    var displayName: String {
        switch self {
        case .visionFeaturePrint:
            return String(localized: "Vision")
        case .faceAndClothing:
            return String(localized: "Face + Clothing")
        }
    }

    var description: String {
        switch self {
        case .visionFeaturePrint:
            return String(localized: "Apple Vision feature prints (face-only). Best when matching against the Known People database.")
        case .faceAndClothing:
            return String(localized: "Combines face and torso features (face-only first, then clothing for leftovers). Best for within-folder clustering when Known People is off.")
        }
    }
}
