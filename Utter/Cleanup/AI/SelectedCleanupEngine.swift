import Foundation

struct MissingCleanupKeyError: Error {}

/// Reads settings for each dictation so changes apply without restarting the pipeline.
@MainActor struct SelectedCleanupEngine: CleanupEngine {
    let settings: CleanupSettings
    let apiKeyStore: APIKeyStore
    let openRouter: OpenRouterCleanupEngine
    let onDevice: AppleFoundationModelsCleanupEngine

    init(settings: CleanupSettings, apiKeyStore: APIKeyStore, session: URLSession = .shared,
         onDeviceProvider: (any OnDeviceLanguageModelProviding)? = nil) {
        self.settings = settings
        self.apiKeyStore = apiKeyStore
        openRouter = OpenRouterCleanupEngine(settings: settings, apiKeyStore: apiKeyStore, session: session)
        onDevice = AppleFoundationModelsCleanupEngine(settings: settings, provider: onDeviceProvider)
    }

    private var hasOpenRouterKey: Bool {
        (try? !apiKeyStore.read().isEmpty) == true
    }

    func prewarm() {
        switch settings.engine {
        case .off:
            break
        case .onDevice:
            onDevice.prewarm()
        case .openRouter:
            if hasOpenRouterKey {
                openRouter.prewarm()
            }
        }
    }

    func prewarm(context: DictationContext) {
        switch settings.engine {
        case .off:
            break
        case .onDevice:
            onDevice.prewarm(context: context)
        case .openRouter:
            if hasOpenRouterKey {
                openRouter.prewarm()
            }
        }
    }

    func clean(_ rawText: String, context: DictationContext) async throws -> String {
        switch settings.engine {
        case .off:
            let needsTranslation = context.needsEnglishTranslation ?? DictationPipeline.requiresEnglishTranslation(rawText)
            guard needsTranslation else { return rawText }
            if hasOpenRouterKey {
                return try await TimedCleanupEngine(engine: openRouter).clean(rawText, context: context)
            }
            if onDevice.isAvailable(for: settings.preferredLocale) {
                return try await TimedCleanupEngine(engine: onDevice).clean(rawText, context: context)
            }
            return rawText
        case .openRouter:
            guard try !apiKeyStore.read().isEmpty else { throw MissingCleanupKeyError() }
            return try await TimedCleanupEngine(engine: openRouter).clean(rawText, context: context)
        case .onDevice:
            let needsTranslation = context.needsEnglishTranslation ?? DictationPipeline.requiresEnglishTranslation(rawText)
            if needsTranslation, hasOpenRouterKey {
                do {
                    return try await TimedCleanupEngine(engine: openRouter).clean(rawText, context: context)
                } catch {
                    if error is CancellationError { throw error }
                    return try await TimedCleanupEngine(engine: onDevice).clean(rawText, context: context)
                }
            }
            do {
                let cleaned = try await TimedCleanupEngine(engine: onDevice).clean(rawText, context: context)
                if DictationPipeline.containsNonLatinScript(cleaned), hasOpenRouterKey {
                    return try await TimedCleanupEngine(engine: openRouter).clean(rawText, context: context)
                }
                return cleaned
            } catch {
                if error is CancellationError { throw error }
                if hasOpenRouterKey {
                    return try await TimedCleanupEngine(engine: openRouter).clean(rawText, context: context)
                }
                throw error
            }
        }
    }
}
