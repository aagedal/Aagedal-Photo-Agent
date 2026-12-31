import CoreGraphics
import Foundation
import os

private nonisolated let autoDraftVLMLog = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "com.aagedal.photo-agent",
    category: "AutoDevelopVLM"
)

extension AutoDevelopVLMAdvisor {
    /// Resolves the currently configured vision-capable backend (if any) from `DescriptionAssistantModelSetup`.
    @MainActor
    static func resolveConfiguredVisionBackend() -> DescriptionAssistantBackend? {
        // The model setup is hidden with the Description Assistant, so don't use a model the
        // user can no longer see or change.
        guard DescriptionAssistantAvailability.isAvailable else { return nil }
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
    nonisolated static func live(backend: DescriptionAssistantBackend?) -> AutoDevelopVLMAdvisor {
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
