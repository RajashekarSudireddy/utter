import Foundation
import FoundationModels

@MainActor protocol OnDeviceLanguageModelProviding: Sendable {
    var availability: SystemLanguageModel.Availability { get }
    func supportsLocale(_ locale: Locale) -> Bool
    func prewarm(locale: Locale)
    func respond(instructions: String, prompt: String, locale: Locale) async throws -> String
}

@MainActor private final class SystemOnDeviceLanguageModel: OnDeviceLanguageModelProviding {
    private func makeModel() -> SystemLanguageModel {
        AppleFoundationModelsCleanupEngine.makeSystemModel()
    }

    var availability: SystemLanguageModel.Availability {
        makeModel().availability
    }

    func supportsLocale(_ locale: Locale) -> Bool {
        makeModel().supportsLocale(locale)
    }

    func prewarm(locale: Locale) {
        let model = makeModel()
        guard AppleFoundationModelsCleanupEngine.unavailableReason(
            for: model.availability,
            localeSupported: model.supportsLocale(locale),
            locale: locale
        ) == nil else { return }
        LanguageModelSession(model: model).prewarm()
    }

    func respond(instructions: String, prompt: String, locale: Locale) async throws -> String {
        let model = makeModel()
        if let reason = AppleFoundationModelsCleanupEngine.unavailableReason(
            for: model.availability,
            localeSupported: model.supportsLocale(locale),
            locale: locale
        ) {
            throw UtterError.message(reason)
        }
        let session = LanguageModelSession(model: model, instructions: instructions)
        let response = try await session.respond(to: prompt, options: GenerationOptions(temperature: 0.1))
        return response.content
    }
}

@MainActor struct AppleFoundationModelsCleanupEngine: CleanupEngine {
    nonisolated static let maximumTranscriptCharacters = 8_000
    let settings: CleanupSettings
    private let provider: any OnDeviceLanguageModelProviding

    init(settings: CleanupSettings, provider: (any OnDeviceLanguageModelProviding)? = nil) {
        self.settings = settings
        self.provider = provider ?? SystemOnDeviceLanguageModel()
    }

    nonisolated static func makeSystemModel() -> SystemLanguageModel {
        SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
    }

    static func unavailableReason(locale: Locale = .current) -> String? {
        let model = makeSystemModel()
        return unavailableReason(for: model.availability, localeSupported: model.supportsLocale(locale), locale: locale)
    }

    static func unavailableReason(
        for availability: SystemLanguageModel.Availability,
        localeSupported: Bool = true,
        locale: Locale = .current
    ) -> String? {
        switch availability {
        case .available:
            guard localeSupported else {
                let name = Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
                return "Apple Intelligence does not support \(name). Choose OpenRouter or Off."
            }
            return nil
        case .unavailable(let reason):
            switch reason {
            case .appleIntelligenceNotEnabled: return "Apple Intelligence is off. Enable it in System Settings → Apple Intelligence & Siri."
            case .deviceNotEligible: return "This Mac does not support Apple Intelligence. Choose OpenRouter or Off."
            case .modelNotReady: return "The on-device model is not ready. Wait for its download to finish and try again."
            @unknown default: return "The on-device model is unavailable. Choose OpenRouter or Off."
            }
        }
    }

    func prewarm() {
        let locale = settings.preferredLocale
        guard Self.unavailableReason(
            for: provider.availability,
            localeSupported: provider.supportsLocale(locale),
            locale: locale
        ) == nil else { return }
        provider.prewarm(locale: locale)
    }

    func clean(_ rawText: String, context: DictationContext) async throws -> String {
        let locale = settings.preferredLocale
        if let reason = Self.unavailableReason(
            for: provider.availability,
            localeSupported: provider.supportsLocale(locale),
            locale: locale
        ) {
            throw UtterError.message(reason)
        }
        guard rawText.count <= Self.maximumTranscriptCharacters else {
            throw UtterError.message("The transcript is too long for on-device cleanup.")
        }
        let prompt = CleanupPromptBuilder(tone: .resolve(bundleID: context.bundleID, overrides: settings.toneOverrides), hints: context.hints)
        let content = try await provider.respond(instructions: prompt.systemPrompt, prompt: prompt.userPrompt(for: rawText), locale: locale)
        return CleanupPromptBuilder.sanitizeOutput(content)
    }
}
