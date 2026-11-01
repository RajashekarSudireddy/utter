import Foundation

/// Reads settings for each dictation so changes apply without restarting the pipeline.
@MainActor struct SelectedCleanupEngine: CleanupEngine {
    let settings: CleanupSettings
    let openRouter: OpenRouterCleanupEngine
    let onDevice: AppleFoundationModelsCleanupEngine

    init(settings: CleanupSettings, apiKeyStore: APIKeyStore, session: URLSession = .shared) {
        self.settings = settings
        openRouter = OpenRouterCleanupEngine(settings: settings, apiKeyStore: apiKeyStore, session: session)
        onDevice = AppleFoundationModelsCleanupEngine(settings: settings)
    }

    func clean(_ rawText: String, context: DictationContext) async throws -> String {
        let engine: any CleanupEngine
        switch settings.engine {
        case .off: return rawText
        case .openRouter: engine = openRouter
        case .onDevice: engine = onDevice
        }
        return try await TimedCleanupEngine(engine: engine).clean(rawText, context: context)
    }
}
