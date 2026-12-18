import CoreGraphics
import Foundation
import os

private nonisolated let autoDraftVLMLog = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "com.aagedal.photo-agent",
    category: "AutoDevelopVLM"
)

/// Compact semantic scene advice returned by an optional local Vision-Language Model (VLM)
/// during Advanced Auto Draft. Guides target priorities and flags ambiguous scenes without
/// letting the VLM invent uncalibrated raw slider numbers.
nonisolated struct AutoDevelopVLMGuidance: Equatable, Sendable {
    enum LightingMood: String, Codable, Equatable, Sendable {
        case neutral
        case warmGolden = "warm_golden"
        case coolShade = "cool_shade"
        case mixed
        case coloredStage = "colored_stage"
        case lowKey = "low_key"
    }

    enum SkinToneBand: String, Codable, Equatable, Sendable {
        case none
        case light
        case medium
        case deep
    }

    enum ExposureHint: String, Codable, Equatable, Sendable {
        case darker
        case neutral
        case brighter
    }

    enum WBHint: String, Codable, Equatable, Sendable {
        case cooler
        case neutral
        case warmer
    }

    var lighting: LightingMood = .neutral
    var skinTone: SkinToneBand = .none
    var exposureHint: ExposureHint = .neutral
    var wbHint: WBHint = .neutral
    var unsure: Bool = false
    var reason: String? = nil

    /// Parses a compact JSON object from raw model output (tolerates markdown fences or surrounding prose).
    static func parse(from rawText: String) -> AutoDevelopVLMGuidance? {
        guard let start = rawText.firstIndex(of: "{"),
              let end = rawText.lastIndex(of: "}"),
              start < end else { return nil }
        let slice = String(rawText[start...end])
        guard let data = slice.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        var guidance = AutoDevelopVLMGuidance()
        if let rawLighting = (dict["lighting"] as? String)?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines),
           let mood = LightingMood(rawValue: rawLighting) {
            guidance.lighting = mood
        }
        if let rawSkin = (dict["skin_tone"] as? String)?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines),
           let band = SkinToneBand(rawValue: rawSkin) {
            guidance.skinTone = band
        }
        if let rawExp = (dict["exposure_hint"] as? String)?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines),
           let hint = ExposureHint(rawValue: rawExp) {
            guidance.exposureHint = hint
        }
        if let rawWB = (dict["wb_hint"] as? String)?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines),
           let hint = WBHint(rawValue: rawWB) {
            guidance.wbHint = hint
        }
        if let unsure = dict["unsure"] as? Bool {
            guidance.unsure = unsure
        }
        if let reason = (dict["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !reason.isEmpty {
            guidance.reason = String(reason.prefix(90))
        }
        return guidance
    }
}

/// Bridges Advanced Auto Draft to whichever vision-capable local model is already configured in
/// Description Assistant (Apple Foundation Models Vision or a local MLX VLM folder).
/// Never triggers downloads and returns `nil` cleanly when no vision model is available or busy.
nonisolated struct AutoDevelopVLMAdvisor: Sendable {
    typealias AdvisorClosure = @Sendable (_ image: CGImage) async -> AutoDevelopVLMGuidance?

    static let instructions = """
    You are a photo colorist assistant inspecting an unedited photo before automatic exposure and white balance adjustment.
    Respond with ONLY one compact JSON object and no other text.
    """

    static let prompt = """
    Classify this photo using these exact JSON keys and allowed values:
    - "lighting": "neutral" | "warm_golden" | "cool_shade" | "mixed" | "colored_stage" | "low_key"
    - "skin_tone": "none" | "light" | "medium" | "deep" (primary person's natural skin tone, or "none" if no clear person/face)
    - "exposure_hint": "darker" | "neutral" | "brighter"
    - "wb_hint": "cooler" | "neutral" | "warmer"
    - "unsure": true | false (true only if lighting is mixed/strongly colored or exposure intent is genuinely ambiguous)
    - "reason": short <=8-word note if unsure is true, otherwise ""
    """

    let advise: AdvisorClosure

    init(advise: @escaping AdvisorClosure) {
        self.advise = advise
    }

    static let disabled = AutoDevelopVLMAdvisor { _ in nil }

    /// Resolves the currently configured vision-capable backend (if any) from `DescriptionAssistantModelSetup`.
    @MainActor
    static func resolveConfiguredVisionBackend() -> DescriptionAssistantBackend? {
        let setup = DescriptionAssistantModelSetup.shared
        switch setup.provider {
        case .appleFoundationModels:
            guard setup.appleAvailability.isAvailable, setup.appleSupportsImages else { return nil }
            return .appleFoundationModels
        case .localModel:
            guard let dir = setup.directory, DescriptionAssistantService.supportsImages(dir) else { return nil }
            return .localModel(dir)
        }
    }

    /// Live advisor using the configured vision-capable backend via `DescriptionAssistantService.shared`.
    static func live(backend: DescriptionAssistantBackend?) -> AutoDevelopVLMAdvisor {
        guard let backend else { return .disabled }
        return AutoDevelopVLMAdvisor { cgImage in
            guard !Task.isCancelled else { return nil }
            do {
                let raw = try await DescriptionAssistantService.shared.analyzeImageForAutoDraft(
                    cgImage: cgImage,
                    prompt: Self.prompt,
                    instructions: Self.instructions,
                    backend: backend
                )
                return AutoDevelopVLMGuidance.parse(from: raw)
            } catch {
                autoDraftVLMLog.debug("Advanced Auto Draft VLM advisory skipped: \(error.localizedDescription)")
                return nil
            }
        }
    }
}
