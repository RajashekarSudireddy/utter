import Foundation
import Testing
@testable import Utter

@MainActor private final class SuspendedCleanup: CleanupEngine {
    var continuation: CheckedContinuation<String, any Error>?
    func clean(_ rawText: String, context: DictationContext) async throws -> String {
        try await withCheckedThrowingContinuation { continuation = $0 }
    }
}

@MainActor struct TimedCleanupTests {
    let context = DictationContext(bundleID: nil, appName: "Test", processID: 1)

    @Test func deadlineReturnsWithoutWaitingForUncooperativeEngine() async {
        let suspended = SuspendedCleanup()
        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await TimedCleanupEngine(engine: suspended, timeout: .milliseconds(20)).clean("original words", context: context)
            Issue.record("Expected cleanup timeout")
        } catch {
            #expect(error.localizedDescription == "Cleanup timed out.")
        }
        #expect(start.duration(to: clock.now) < .seconds(2))
        // A late provider response must be ignored without resuming the caller twice.
        suspended.continuation?.resume(returning: "late result")
    }

    @Test func cancellationReturnsWithoutWaitingForUncooperativeEngine() async {
        let suspended = SuspendedCleanup()
        let operation = Task { try await TimedCleanupEngine(engine: suspended).clean("words", context: context) }
        for _ in 0..<1000 {
            if suspended.continuation != nil { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(suspended.continuation != nil)
        operation.cancel()
        do { _ = try await operation.value; Issue.record("Expected cancellation") }
        catch { #expect(error is CancellationError) }
        suspended.continuation?.resume(returning: "late result")
    }

    @Test func successfulCleanupAndOffSelection() async throws {
        let raw = "  raw text\n"
        #expect(try await TimedCleanupEngine(engine: PassthroughCleanupEngine()).clean(raw, context: context) == raw)
        let name = "utter-selected-cleanup-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = CleanupSettings(defaults: defaults)
        settings.engine = .off
        #expect(try await SelectedCleanupEngine(settings: settings, apiKeyStore: APIKeyStore(storage: FakeAPIKeyStorage())).clean(raw, context: context) == raw)
    }
}
