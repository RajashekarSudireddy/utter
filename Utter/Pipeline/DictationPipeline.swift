import Foundation
import Observation

struct DictationCompleted: Equatable, Sendable {
    let raw: String
    let cleaned: String
    let app: DictationContext
    let timestamp: Date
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
    /// M2 history can subscribe here. Fired after successful insertion only.
    var onCompleted: ((DictationCompleted) -> Void)?
    private let recorder: AudioRecording
    private let transcription: TranscriptionEngine
    private let postprocess: (String) -> String
    private let cleanup: CleanupEngine
    private let inserter: TextInserting
    private let frontmostApp: () -> DictationContext?
    private let removeFile: (URL) -> Void
    private let maxDuration: Duration
    private var context: DictationContext?
    private var work: [UUID: Task<Void, Never>] = [:]
    private var limit: Task<Void, Never>?
    private var generation = UUID()
    private var isShuttingDown = false

    init(recorder: AudioRecording, transcription: TranscriptionEngine, cleanup: CleanupEngine,
         inserter: TextInserting, maxDuration: Duration = .seconds(600),
         removeFile: @escaping (URL) -> Void = { try? FileManager.default.removeItem(at: $0) },
         postprocess: @escaping (String) -> String = { $0 },
         frontmostApp: @escaping () -> DictationContext?) {
        self.recorder = recorder; self.transcription = transcription; self.cleanup = cleanup
        self.inserter = inserter; self.maxDuration = maxDuration
        self.removeFile = removeFile; self.frontmostApp = frontmostApp; self.postprocess = postprocess
    }

    func start(hints: [String] = []) {
        guard !isShuttingDown, state == .idle || isError else { return }
        guard var app = frontmostApp() else { fail("Focus an app with a text field before dictating."); return }
        app.hints = hints
        do {
            try recorder.start()
            generation = UUID(); context = app; state = .recording
            limit = Task { [weak self, maxDuration] in
                do { try await Task.sleep(for: maxDuration) } catch { return }
                self?.stop()
            }
        } catch { recorder.cancel(); fail(error.localizedDescription) }
    }

    func stop() {
        guard state == .recording, let context else { return }
        limit?.cancel(); limit = nil
        let url: URL
        do { url = try recorder.stop() } catch { fail(error.localizedDescription); return }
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
                state = .cleaning
                var cleaned = raw
                var cleanupFailed = false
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
                    cleanupFailed = true
                }
                guard isCurrent(token) else { return }
                lastTranscript = cleaned
                state = .inserting
                try await inserter.insert(cleaned, into: context)
                guard isCurrent(token) else { return }
                state = .idle
                if cleanupFailed { onCleanupFallback?("Cleanup unavailable · Original transcript pasted") }
                onCompleted?(.init(raw: raw, cleaned: cleaned, app: context, timestamp: Date()))
            } catch {
                if isCurrent(token) { fail(error.localizedDescription) }
            }
        }
    }

    func cancel() {
        generation = UUID()
        limit?.cancel(); limit = nil
        for task in work.values { task.cancel() }
        recorder.cancel(); context = nil; state = .idle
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
