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

    func prewarm() {
        switch settings.engine {
        case .off:
            break
        case .onDevice:
            onDevice.prewarm()
        case .openRouter:
            if (try? !apiKeyStore.read().isEmpty) == true {
                openRouter.prewarm()
            }
        }
    }

    func clean(_ rawText: String, context: DictationContext) async throws -> String {
        let engine: any CleanupEngine
        switch settings.engine {
        case .off: return rawText
        case .openRouter:
            guard try !apiKeyStore.read().isEmpty else { throw MissingCleanupKeyError() }
            engine = openRouter
        case .onDevice: engine = onDevice
        }
        return try await TimedCleanupEngine(engine: engine).clean(rawText, context: context)
    }
}
