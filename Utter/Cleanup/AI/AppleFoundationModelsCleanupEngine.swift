import Foundation
import FoundationModels

@MainActor protocol OnDeviceLanguageModelProviding: Sendable {
    var availability: SystemLanguageModel.Availability { get }
    func supportsLocale(_ locale: Locale) -> Bool
    func prewarm(locale: Locale)
    func prewarm(locale: Locale, instructions: String, promptPrefix: String?)
    func respond(instructions: String, prompt: String, locale: Locale) async throws -> String
}

extension OnDeviceLanguageModelProviding {
    func prewarm(locale: Locale, instructions: String, promptPrefix: String?) {
        prewarm(locale: locale)
    }
}

@MainActor private final class SystemOnDeviceLanguageModel: OnDeviceLanguageModelProviding {
    private let model: SystemLanguageModel
    private var warmSession: (instructions: String, promptPrefix: String?, session: LanguageModelSession)?

    init(model: SystemLanguageModel = AppleFoundationModelsCleanupEngine.sharedSystemModel) {
        self.model = model
    }

    var availability: SystemLanguageModel.Availability {
        model.availability
    }

    func supportsLocale(_ locale: Locale) -> Bool {
        model.supportsLocale(locale)
    }

    func prewarm(locale: Locale) {
        prewarm(
            locale: locale,
            instructions: CleanupPromptBuilder(tone: .neutral, hints: []).systemPrompt,
            promptPrefix: nil
        )
    }

    func prewarm(locale: Locale, instructions: String, promptPrefix: String?) {
        guard AppleFoundationModelsCleanupEngine.unavailableReason(
            for: model.availability,
            localeSupported: model.supportsLocale(locale),
            locale: locale
        ) == nil else {
            warmSession = nil
            return
        }
        if let existing = warmSession,
           existing.instructions == instructions,
           !existing.session.isResponding {
            if existing.promptPrefix != promptPrefix {
                existing.session.prewarm(promptPrefix: promptPrefix.map { Prompt($0) })
                warmSession = (instructions, promptPrefix, existing.session)
            }
            return
        }
        let session = LanguageModelSession(model: model, instructions: instructions)
        session.prewarm(promptPrefix: promptPrefix.map { Prompt($0) })
        warmSession = (instructions, promptPrefix, session)
    }

    func respond(instructions: String, prompt: String, locale: Locale) async throws -> String {
        if let reason = AppleFoundationModelsCleanupEngine.unavailableReason(
            for: model.availability,
            localeSupported: model.supportsLocale(locale),
            locale: locale
        ) {
            warmSession = nil
            throw UtterError.message(reason)
        }
        // Consume any prewarmed session once so prior dictations never leak into transcript history.
        let session: LanguageModelSession
        let cachedPrefix: String?
        if let existing = warmSession,
           existing.instructions == instructions,
           !existing.session.isResponding {
            session = existing.session
            cachedPrefix = existing.promptPrefix
            warmSession = nil
        } else {
            cachedPrefix = nil
            session = LanguageModelSession(model: model, instructions: instructions)
        }
        let maxTokens = min(2_048, max(128, (prompt.utf8.count / 2) + 256))
        let content = try await Self.generate(session: session, prompt: prompt, maxTokens: maxTokens)
        // Immediately prewarm a fresh replacement session for the next dictation.
        let next = LanguageModelSession(model: model, instructions: instructions)
        next.prewarm(promptPrefix: cachedPrefix.map { Prompt($0) })
        warmSession = (instructions, cachedPrefix, next)
        return content
    }

    nonisolated private static func generate(
        session: LanguageModelSession,
        prompt: String,
        maxTokens: Int
    ) async throws -> String {
        let options = GenerationOptions(
            samplingMode: .greedy,
            maximumResponseTokens: maxTokens
        )
        let response = try await session.respond(to: prompt, options: options)
        return response.content
    }
}

@MainActor struct AppleFoundationModelsCleanupEngine: CleanupEngine {
    nonisolated static let maximumTranscriptCharacters = 8_000
    nonisolated static let sharedSystemModel = makeSystemModel()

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
        let model = sharedSystemModel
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

    func isAvailable(for locale: Locale) -> Bool {
        Self.unavailableReason(
            for: provider.availability,
            localeSupported: provider.supportsLocale(locale),
            locale: locale
        ) == nil
    }

    func prewarm() {
        let locale = settings.preferredLocale
        guard isAvailable(for: locale) else { return }
        provider.prewarm(locale: locale)
    }

    func prewarm(context: DictationContext) {
        let locale = settings.preferredLocale
        guard isAvailable(for: locale) else { return }
        let prompt = CleanupPromptBuilder(
            tone: .resolve(bundleID: context.bundleID, overrides: settings.toneOverrides),
            hints: context.hints
        )
        provider.prewarm(locale: locale, instructions: prompt.systemPrompt, promptPrefix: prompt.promptPrefix)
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
