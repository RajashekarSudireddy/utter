import Foundation

struct DictationContext: Equatable, Sendable {
    var bundleID: String?
    var appName: String
    var processID: Int32
    var hints: [String] = []
    var needsEnglishTranslation: Bool? = nil
}

@MainActor protocol CleanupEngine: Sendable {
    func clean(_ rawText: String, context: DictationContext) async throws -> String
    func prewarm()
    func prewarm(context: DictationContext)
}

extension CleanupEngine {
    func prewarm() {}
    func prewarm(context: DictationContext) { prewarm() }
}

struct PassthroughCleanupEngine: CleanupEngine {
    func clean(_ rawText: String, context: DictationContext) async throws -> String { rawText }
}
