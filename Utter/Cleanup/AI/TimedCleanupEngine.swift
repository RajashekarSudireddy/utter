import Foundation

/// The deadline must not wait for a provider that ignores cooperative cancellation.
@MainActor struct TimedCleanupEngine: CleanupEngine {
    let engine: any CleanupEngine
    nonisolated static let deadlineSeconds: TimeInterval = 4
    nonisolated static let deadline: Duration = .seconds(deadlineSeconds)
    var timeout: Duration = Self.deadline

    func prewarm() {
        engine.prewarm()
    }

    func clean(_ rawText: String, context: DictationContext) async throws -> String {
        try Task.checkCancellation()
        let pending = PendingCleanup()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending.continuation = continuation
                pending.operation = Task { @MainActor in
                    do { pending.finish(.success(try await engine.clean(rawText, context: context))) }
                    catch { pending.finish(.failure(error)) }
                }
                pending.timer = Task { @MainActor in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    pending.finish(.failure(CleanupTimeoutError()))
                }
            }
        } onCancel: {
            Task { @MainActor in pending.finish(.failure(CancellationError())) }
        }
    }
}

@MainActor private final class PendingCleanup {
    var continuation: CheckedContinuation<String, any Error>?
    var operation: Task<Void, Never>?
    var timer: Task<Void, Never>?

    func finish(_ result: Result<String, any Error>) {
        guard let continuation else { return }
        self.continuation = nil
        operation?.cancel(); operation = nil
        timer?.cancel(); timer = nil
        continuation.resume(with: result)
    }
}

struct CleanupTimeoutError: LocalizedError {
    var errorDescription: String? { "Cleanup timed out." }
}
