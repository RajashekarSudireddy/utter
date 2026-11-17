import Foundation

struct DictationContext: Equatable, Sendable {
    var bundleID: String?
    var appName: String
    var processID: Int32
    var hints: [String] = []
}

@MainActor protocol CleanupEngine: Sendable {
    func clean(_ rawText: String, context: DictationContext) async throws -> String
    func prewarm()
}

extension CleanupEngine {
    func prewarm() {}
}

struct PassthroughCleanupEngine: CleanupEngine {
    func clean(_ rawText: String, context: DictationContext) async throws -> String { rawText }
}
