import Foundation
import FoundationModels

@MainActor struct AppleFoundationModelsCleanupEngine: CleanupEngine {
    let settings: CleanupSettings

    static func unavailableReason(for availability: SystemLanguageModel.Availability = SystemLanguageModel.default.availability) -> String? {
        switch availability {
        case .available: return nil
        case .unavailable(let reason):
            switch reason {
            case .appleIntelligenceNotEnabled: return "Apple Intelligence is off. Enable it in System Settings → Apple Intelligence & Siri."
            case .deviceNotEligible: return "This Mac does not support Apple Intelligence. Choose OpenRouter or Off."
            case .modelNotReady: return "The on-device model is not ready. Wait for its download to finish and try again."
            @unknown default: return "The on-device model is unavailable. Choose OpenRouter or Off."
            }
        }
    }

    func clean(_ rawText: String, context: DictationContext) async throws -> String {
        if let reason = Self.unavailableReason() { throw UtterError.message(reason) }
        let prompt = CleanupPromptBuilder(tone: .resolve(bundleID: context.bundleID, overrides: settings.toneOverrides), hints: context.hints)
        let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
        let session = LanguageModelSession(model: model, instructions: prompt.systemPrompt)
        let response = try await session.respond(to: prompt.userPrompt(for: rawText), options: GenerationOptions(temperature: 0.1))
        return response.content
    }
}

