import Foundation
import NaturalLanguage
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
        UtterCoreBridge.callStringOrFallback(fallback: "", initialCapacity: 128) { out, outLen, outHandle, outStatus in
            utter_state_format_latency(stt, cleanup, total, out, outLen, outHandle, outStatus)
        }
    }
}

struct DictationCompleted: Equatable, Sendable {
    let raw: String
    let cleaned: String
    let app: DictationContext
    let timestamp: Date
    var cleanupStatus: CleanupStatus = .ok
    var latency: DictationLatency? = nil
}

private final class SharedLanguageRecognizer: @unchecked Sendable {
    static let shared = SharedLanguageRecognizer()
    private let lock = OSAllocatedUnfairLock()
    private let recognizer = NLLanguageRecognizer()

    func hypotheses(for text: String) -> [NLLanguage: Double] {
        lock.withLock {
            recognizer.reset()
            recognizer.processString(text)
            return recognizer.languageHypotheses(withMaximum: 3)
        }
    }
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
    private let tonePreset: (DictationContext) -> TonePreset
    private enum CorePhase {
        static let idle: UInt8 = 0
        static let error: UInt8 = 5
    }
    private static let latencyLogger = Logger(subsystem: "com.rajashekar.utter", category: "latency")
    private static let cleanupLogger = Logger(subsystem: "com.rajashekar.utter", category: "cleanup")
    private let handle: UInt64
    private var context: DictationContext?
    private var work: [UInt64: Task<Void, Never>] = [:]
    private var limit: Task<Void, Never>?

    init(recorder: AudioRecording, transcription: TranscriptionEngine, cleanup: CleanupEngine,
         inserter: TextInserting, maxDuration: Duration = .seconds(600),
         removeFile: @escaping (URL) -> Void = { try? FileManager.default.removeItem(at: $0) },
         postprocess: @escaping (String) -> String = { $0 },
         cleanupEnabled: @escaping () -> Bool = { true },
         tonePreset: @escaping (DictationContext) -> TonePreset = { TonePreset.resolve(bundleID: $0.bundleID) },
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         frontmostApp: @escaping () -> DictationContext?) {
        self.recorder = recorder; self.transcription = transcription; self.cleanup = cleanup
        self.inserter = inserter; self.maxDuration = maxDuration
        self.removeFile = removeFile; self.frontmostApp = frontmostApp; self.postprocess = postprocess
        self.now = now; self.cleanupEnabled = cleanupEnabled; self.tonePreset = tonePreset
        UtterCoreBridge.ensureThread()
        self.handle = utter_state_pipeline_new()
    }

    deinit {
        if handle != 0 {
            UtterCoreBridge.ensureThread()
            _ = utter_state_pipeline_free(handle)
        }
    }

    var canStart: Bool {
        UtterCoreBridge.ensureThread()
        return utter_state_pipeline_can_start(handle)
    }

    var activeTargetBundleID: String? {
        context?.bundleID
    }

    var hasCancelableWork: Bool {
        UtterCoreBridge.ensureThread()
        return utter_state_pipeline_has_cancelable_work(handle)
    }

    nonisolated static func containsNonLatinScript(_ raw: String) -> Bool {
        UtterCoreBridge.ensureThread()
        return UtterCoreBridge.withUTF8(raw) { ptr, len in
            utter_cleanup_contains_non_latin(ptr, len)
        }
    }

    nonisolated static func requiresEnglishTranslation(_ raw: String) -> Bool {
        enum ProbeResult {
            case nonASCIIWord
            case none
            case probe(String)
        }
        let result: ProbeResult = UtterCoreBridge.withUTF8(raw) { ptr, len in
            UtterCoreBridge.ensureThread()
            if utter_cleanup_has_non_ascii_word_scalar(ptr, len) {
                return .nonASCIIWord
            }
            let extracted = try? UtterCoreBridge.callOptionalString(initialCapacity: min(max(len, 128), 1024)) { out, outLen, outHandle, outStatus in
                utter_cleanup_extract_language_probe(ptr, len, out, outLen, outHandle, outStatus)
            }
            guard let extracted else {
                return .none
            }
            return .probe(extracted)
        }
        switch result {
        case .nonASCIIWord:
            return true
        case .none:
            return false
        case .probe(let text):
            let hypotheses = SharedLanguageRecognizer.shared.hypotheses(for: text)
            if let (lang, score) = hypotheses.max(by: { $0.value < $1.value }),
               lang != .english,
               lang != .undetermined,
               score >= 0.30,
               (hypotheses[.english] ?? 0) < 0.22 {
                return true
            }
            return false
        }
    }

    static func shouldSkipAsShortTranscript(_ raw: String, tone: TonePreset, needsTranslation: Bool? = nil) -> Bool {
        let resolvedNeedsTranslation = needsTranslation ?? (tone == .code ? false : requiresEnglishTranslation(raw))
        UtterCoreBridge.ensureThread()
        return UtterCoreBridge.withUTF8(raw) { ptr, len in
            utter_cleanup_should_skip_short(ptr, len, UtterCoreBridge.toneCode(tone), resolvedNeedsTranslation)
        }
    }

    func start(hints: [String] = []) {
        guard canStart else { return }
        guard var app = frontmostApp() else { fail("Focus an app with a text field before dictating."); return }
        app.hints = hints
        do {
            recorder.onBuffer = transcription.beginRecording(hints: hints)
            try recorder.start()
            UtterCoreBridge.ensureThread()
            let token = utter_state_pipeline_start_recording(handle)
            guard token != 0 else {
                recorder.cancel(); recorder.onBuffer = nil; transcription.cancelRecording()
                return
            }
            context = app; state = .recording
            transcription.prewarm()
            if cleanupEnabled() { cleanup.prewarm(context: app) }
            limit = Task { [weak self, maxDuration] in
                do { try await Task.sleep(for: maxDuration) } catch { return }
                self?.stop()
            }
        } catch { recorder.cancel(); recorder.onBuffer = nil; transcription.cancelRecording(); fail(error.localizedDescription) }
    }

    func handleRecorderInterruption() {
        guard state == .recording else { return }
        stop()
    }

    func stop() {
        guard state == .recording, let context else { return }
        limit?.cancel(); limit = nil
        let releasedAt = now()
        let url: URL
        do { url = try recorder.stop(); recorder.onBuffer = nil }
        catch { recorder.onBuffer = nil; transcription.cancelRecording(); fail(error.localizedDescription); return }
        UtterCoreBridge.ensureThread()
        let token = utter_state_pipeline_generation(handle)
        guard utter_state_pipeline_begin_transcribing(handle, token) else { return }
        state = .transcribing
        let removeFile = self.removeFile
        work[token] = Task { [weak self] in
            defer {
                removeFile(url)
                self?.work[token] = nil
            }
            guard let self else { return }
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
                let isCleanupActive = cleanupEnabled()
                let needsTranslation = Self.requiresEnglishTranslation(raw)
                var cleanupContext = context
                cleanupContext.needsEnglishTranslation = needsTranslation
                let shortTranscript = !needsTranslation && Self.shouldSkipAsShortTranscript(
                    raw,
                    tone: tonePreset(context),
                    needsTranslation: false
                )
                if (shortTranscript || !isCleanupActive) && !needsTranslation {
                    cleanupStatus = shortTranscript ? .shortTranscript : .disabled
                    cleaned = postprocess(raw)
                    if cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { cleaned = raw }
                } else {
                    UtterCoreBridge.ensureThread()
                    guard utter_state_pipeline_begin_cleaning(handle, token) else { return }
                    state = .cleaning
                    let cleanupStartedAt = now()
                    do {
                        let prepared = try await cleanup.clean(raw, context: cleanupContext)
                        guard isCurrent(token) else { return }
                        guard !prepared.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            throw UtterError.message("The prepared transcript was empty.")
                        }
                        if !isCleanupActive && prepared == raw {
                            cleanupStatus = .disabled
                        }
                        let result = postprocess(prepared)
                        guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            throw UtterError.message("The prepared transcript was empty.")
                        }
                        cleaned = result
                    } catch {
                        guard isCurrent(token) else { return }
                        if !isCleanupActive, error is MissingCleanupKeyError {
                            cleanupStatus = .disabled
                        } else if error is MissingCleanupKeyError {
                            cleanupStatus = .missingKey
                            Self.cleanupLogger.notice("Cleanup skipped because no OpenRouter API key is configured.")
                        } else if error is CleanupTimeoutError || (error as? URLError)?.code == .timedOut {
                            cleanupStatus = .timedOut
                            Self.cleanupLogger.warning("Cleanup timed out: \(error.localizedDescription, privacy: .public)")
                        } else {
                            cleanupStatus = .failed
                            Self.cleanupLogger.error("Cleanup failed: \(error.localizedDescription, privacy: .public)")
                        }
                        let fallback = postprocess(raw)
                        cleaned = fallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? raw : fallback
                    }
                    cleanupDuration = cleanupStatus == .disabled ? 0 : (now() - cleanupStartedAt)
                }
                guard isCurrent(token) else { return }
                UtterCoreBridge.ensureThread()
                let enteredInserting = UtterCoreBridge.withUTF8(cleaned) { ptr, len in
                    utter_state_pipeline_begin_inserting(self.handle, token, ptr, len)
                }
                guard enteredInserting else { return }
                lastTranscript = cleaned
                state = .inserting
                var pastedAt: TimeInterval?
                try await inserter.insert(cleaned, into: context, onPaste: {
                    UtterCoreBridge.ensureThread()
                    _ = utter_state_pipeline_mark_committed(self.handle, token)
                    pastedAt = self.now()
                })
                let pasteCommitted = pastedAt != nil
                guard pasteCommitted || isCurrent(token) else { return }
                UtterCoreBridge.ensureThread()
                let wasCurrentGeneration = utter_state_pipeline_is_current(handle, token)
                _ = utter_state_pipeline_finish_insertion(handle, token)
                if wasCurrentGeneration { state = .idle }
                guard !isShuttingDown else { return }
                if state == .idle, let notice = cleanupStatus.fallbackNotice { onCleanupFallback?(notice) }
                let latency = DictationLatency(stt: sttDuration, cleanup: cleanupDuration,
                                               total: (pastedAt ?? now()) - releasedAt)
                Self.latencyLogger.info("\(latency.label, privacy: .public) · cleanup \(cleanupStatus.rawValue, privacy: .public)")
                onCompleted?(.init(raw: raw, cleaned: cleaned, app: context, timestamp: Date(),
                                   cleanupStatus: cleanupStatus, latency: latency))
            } catch {
                failIfCurrent(token, error.localizedDescription)
            }
        }
    }

    func cancel() {
        UtterCoreBridge.ensureThread()
        let transitionedToIdle = utter_state_pipeline_cancel(handle)
        cancelActiveEffects()
        if transitionedToIdle { state = .idle }
    }
    /// Normal termination must wait for audio deletion and any in-flight paste restoration.
    func shutdown() async {
        UtterCoreBridge.ensureThread()
        let prevPhase = utter_state_pipeline_phase(handle)
        _ = utter_state_pipeline_begin_shutdown(handle)
        cancelActiveEffects()
        if prevPhase != CorePhase.idle && prevPhase != CorePhase.error { state = .idle }
        let pending = Array(work.values)
        for task in pending { await task.value }
        await inserter.waitForPendingRestore()
    }
    func dismissError() {
        UtterCoreBridge.ensureThread()
        guard utter_state_pipeline_phase(handle) == CorePhase.error else { return }
        _ = utter_state_pipeline_dismiss_error(handle)
        state = .idle
    }
    private var isShuttingDown: Bool {
        UtterCoreBridge.ensureThread()
        let phase = utter_state_pipeline_phase(handle)
        return (phase == CorePhase.idle || phase == CorePhase.error) && !utter_state_pipeline_can_start(handle)
    }
    private func cancelActiveEffects() {
        limit?.cancel(); limit = nil
        for task in work.values { task.cancel() }
        recorder.cancel(); recorder.onBuffer = nil; transcription.cancelRecording(); context = nil
    }
    private func isCurrent(_ token: UInt64) -> Bool {
        guard !Task.isCancelled else { return false }
        UtterCoreBridge.ensureThread()
        return utter_state_pipeline_is_current(handle, token)
    }
    private func fail(_ message: String) {
        UtterCoreBridge.ensureThread()
        UtterCoreBridge.withUTF8(message) { ptr, len in
            _ = utter_state_pipeline_fail(handle, ptr, len)
        }
        state = .error(message)
    }
    private func failIfCurrent(_ token: UInt64, _ message: String) {
        guard !Task.isCancelled else { return }
        UtterCoreBridge.ensureThread()
        let transitioned = UtterCoreBridge.withUTF8(message) { ptr, len in
            utter_state_pipeline_fail_if_current(handle, token, ptr, len)
        }
        if transitioned { state = .error(message) }
    }
}
