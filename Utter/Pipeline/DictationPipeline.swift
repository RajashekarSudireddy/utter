import Foundation
import Observation
import os

enum CleanupStatus: String, Sendable {
    case ok
    case timedOut = "skipped (timed out)"
    case failed = "skipped (error)"
    case shortTranscript = "skipped (3 words or fewer)"
    case missingKey = "skipped (no API key)"
    case disabled = "skipped (disabled)"

    var label: String { self == .ok ? "Cleanup completed" : "Cleanup \(rawValue)" }
    var fallbackNotice: String? {
        switch self {
        case .timedOut: "Cleanup skipped (timed out). Pasted raw text."
        case .failed: "Cleanup skipped (error). Pasted raw text."
        default: nil
        }
    }
}

struct DictationLatency: Equatable, Sendable {
    let stt: Double
    let cleanup: Double
    let total: Double
    var label: String {
        String(format: "STT %.1f s · Cleanup %.1f s · Total %.1f s", stt, cleanup, total)
    }
}

struct DictationCompleted: Equatable, Sendable {
    let raw: String
    let cleaned: String
    let app: DictationContext
    let timestamp: Date
    var cleanupStatus: CleanupStatus = .ok
    var latency: DictationLatency? = nil
    var durationSeconds: Double? = nil
}

@MainActor @Observable final class DictationPipeline {
    enum State: Equatable {
        case idle, recording, transcribing, cleaning, inserting, error(String)
        var label: String {
            switch self {
            case .idle: "Ready to dictate"
            case .recording: "Recording"
            case .transcribing: "Transcribing…"
            case .cleaning: "Preparing text…"
            case .inserting: "Pasting…"
            case .error(let message): message
            }
        }
    }
    private(set) var state: State = .idle { didSet { onStateChange?(state) } }
    private(set) var lastTranscript = ""
    var onCleanupFallback: ((String) -> Void)?
    var onStateChange: ((State) -> Void)?
    /// History subscribes here. Fired after successful insertion only.
    var onCompleted: ((DictationCompleted) -> Void)?
    private let recorder: AudioRecording
    private let transcription: TranscriptionEngine
    private let postprocess: (String) -> String
    private let cleanup: CleanupEngine
    private let inserter: TextInserting
    private let frontmostApp: () -> DictationContext?
    private let removeFile: (URL) -> Void
    private let maxDuration: Duration
    private let now: () -> TimeInterval
    private let cleanupEnabled: () -> Bool
    private static let latencyLogger = Logger(subsystem: "com.rajashekar.utter", category: "latency")
    private var recordingStartedAt: TimeInterval?
    private var context: DictationContext?
    private var work: [UUID: Task<Void, Never>] = [:]
    private var limit: Task<Void, Never>?
    private var generation = UUID()
    private var isShuttingDown = false

    init(recorder: AudioRecording, transcription: TranscriptionEngine, cleanup: CleanupEngine,
         inserter: TextInserting, maxDuration: Duration = .seconds(600),
         removeFile: @escaping (URL) -> Void = { try? FileManager.default.removeItem(at: $0) },
         postprocess: @escaping (String) -> String = { $0 },
         cleanupEnabled: @escaping () -> Bool = { true },
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         frontmostApp: @escaping () -> DictationContext?) {
        self.recorder = recorder; self.transcription = transcription; self.cleanup = cleanup
        self.inserter = inserter; self.maxDuration = maxDuration
        self.removeFile = removeFile; self.frontmostApp = frontmostApp; self.postprocess = postprocess
        self.now = now; self.cleanupEnabled = cleanupEnabled
    }

    func start(hints: [String] = []) {
        guard !isShuttingDown, state == .idle || isError else { return }
        guard var app = frontmostApp() else { fail("Focus an app with a text field before dictating."); return }
        app.hints = hints
        do {
            recorder.onBuffer = transcription.beginRecording(hints: hints)
            try recorder.start()
            generation = UUID(); context = app; recordingStartedAt = ProcessInfo.processInfo.systemUptime; state = .recording
            transcription.prewarm()
            limit = Task { [weak self, maxDuration] in
                do { try await Task.sleep(for: maxDuration) } catch { return }
                self?.stop()
            }
        } catch { recorder.cancel(); recorder.onBuffer = nil; transcription.cancelRecording(); fail(error.localizedDescription) }
    }

    func stop() {
        guard state == .recording, let context else { return }
        limit?.cancel(); limit = nil
        let releasedAt = now()
        let duration = recordingStartedAt.map { max(0, ProcessInfo.processInfo.systemUptime - $0) }
        recordingStartedAt = nil
        let url: URL
        do { url = try recorder.stop(); recorder.onBuffer = nil }
        catch { recorder.onBuffer = nil; transcription.cancelRecording(); fail(error.localizedDescription); return }
        state = .transcribing
        let token = generation
        work[token] = Task { [weak self] in
            guard let self else { return }
            defer {
                self.removeFile(url)
                self.work[token] = nil
            }
            do {
                try Task.checkCancellation()
                let raw = try await transcription.transcribe(audioURL: url, hints: context.hints)
                guard isCurrent(token) else { return }
                guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw UtterError.message("No speech was detected. Try again.")
                }
                let sttDuration = now() - releasedAt
                var cleaned = raw
                var cleanupStatus: CleanupStatus = .ok
                var cleanupDuration: TimeInterval = 0
                let shortTranscript = raw.split(whereSeparator: { $0.isWhitespace }).count <= 3
                if shortTranscript || !cleanupEnabled() {
                    cleanupStatus = shortTranscript ? .shortTranscript : .disabled
                    cleaned = postprocess(raw)
                    if cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { cleaned = raw }
                } else {
                    state = .cleaning
                    let cleanupStartedAt = now()
                    do {
                        let prepared = try await cleanup.clean(raw, context: context)
                        guard isCurrent(token) else { return }
                        guard !prepared.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            throw UtterError.message("The prepared transcript was empty.")
                        }
                        let result = postprocess(prepared)
                        guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            throw UtterError.message("The prepared transcript was empty.")
                        }
                        cleaned = result
                    } catch {
                        guard isCurrent(token) else { return }
                        if error is MissingCleanupKeyError { cleanupStatus = .missingKey }
                        else { cleanupStatus = error is CleanupTimeoutError || (error as? URLError)?.code == .timedOut ? .timedOut : .failed }
                    }
                    cleanupDuration = now() - cleanupStartedAt
                }
                guard isCurrent(token) else { return }
                lastTranscript = cleaned
                state = .inserting
                var pastedAt: TimeInterval?
                try await inserter.insert(cleaned, into: context, onPaste: { pastedAt = self.now() })
                guard isCurrent(token) else { return }
                state = .idle
                if let notice = cleanupStatus.fallbackNotice { onCleanupFallback?(notice) }
                let latency = DictationLatency(stt: sttDuration, cleanup: cleanupDuration,
                                               total: (pastedAt ?? now()) - releasedAt)
                Self.latencyLogger.info("\(latency.label, privacy: .public) · cleanup \(cleanupStatus.rawValue, privacy: .public)")
                onCompleted?(.init(raw: raw, cleaned: cleaned, app: context, timestamp: Date(),
                                   cleanupStatus: cleanupStatus, latency: latency, durationSeconds: duration))
            } catch {
                if isCurrent(token) { fail(error.localizedDescription) }
            }
        }
    }

    func cancel() {
        generation = UUID()
        limit?.cancel(); limit = nil
        for task in work.values { task.cancel() }
        recorder.cancel(); recorder.onBuffer = nil; transcription.cancelRecording(); context = nil; recordingStartedAt = nil; state = .idle
    }
    /// Normal termination must wait for audio deletion and any in-flight paste restoration.
    func shutdown() async {
        isShuttingDown = true
        cancel()
        let pending = Array(work.values)
        for task in pending { await task.value }
    }
    func dismissError() { if isError { state = .idle } }
    private var isError: Bool { if case .error = state { true } else { false } }
    private func isCurrent(_ token: UUID) -> Bool { generation == token && !Task.isCancelled }
    private func fail(_ message: String) { state = .error(message) }
}
