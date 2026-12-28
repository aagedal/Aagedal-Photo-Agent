import Foundation

/// The underlying segmentation engine behind an interactive AI mask. Apple Vision is built in;
/// SAM 2.1 Large is used automatically for Object selection (and Auto/refinement) whenever
/// downloaded in Settings › Develop › Masking Models. Saved masks are engine-agnostic grayscale PNGs.
nonisolated enum AIMaskEngine: String, CaseIterable, Sendable {
    case vision
    case sam21

    /// Master switch for optional on-demand AI mask models (BiRefNet Lite, SkySeg, SAM 2.1 Large).
    static let samExperimentEnabled = true

    var title: String {
        switch self {
        case .vision: return "Vision"
        case .sam21: return "SAM 2.1 Large"
        }
    }

    /// Automatic engine choice for interactive selection: uses SAM 2.1 Large whenever installed
    /// for Object/Auto prompts; keeps Apple Vision's dedicated person model for single-click
    /// Person selections unless refining or box-prompting.
    static func effective(for target: AIMaskTarget, hasPromptBox: Bool = false) -> AIMaskEngine {
        guard samExperimentEnabled, SAM2ModelStore.isInstalled else { return .vision }
        if hasPromptBox { return .sam21 }
        switch target {
        case .object, .automatic:
            return .sam21
        case .person, .face, .subject, .background, .sky:
            return .vision
        }
    }

    /// Compatibility accessor returning SAM 2.1 Large whenever installed, else Vision.
    static var current: AIMaskEngine {
        guard samExperimentEnabled, SAM2ModelStore.isInstalled else { return .vision }
        return .sam21
    }
}
