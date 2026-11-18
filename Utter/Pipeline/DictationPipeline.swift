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
    private static let latencyLogger = Logger(subsystem: "com.rajashekar.utter", category: "latency")
    private static let cleanupLogger = Logger(subsystem: "com.rajashekar.utter", category: "cleanup")
    private var context: DictationContext?
    private var work: [UUID: Task<Void, Never>] = [:]
    private var limit: Task<Void, Never>?
    private var generation = UUID()
    private var committedGeneration: UUID?
    private var isShuttingDown = false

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
    }

    var canStart: Bool {
        !isShuttingDown && (state == .idle || isError)
    }

    var activeTargetBundleID: String? {
        context?.bundleID
    }

    var hasCancelableWork: Bool {
        switch state {
        case .recording, .transcribing, .cleaning:
            return true
        case .inserting:
            return committedGeneration != generation
        case .idle, .error:
            return false
        }
    }

    static func shouldSkipAsShortTranscript(_ raw: String, tone: TonePreset) -> Bool {
        if tone == .code { return false }
        let words = raw.split(whereSeparator: { $0.isWhitespace })
        guard words.count <= 3 else { return false }
        if raw.unicodeScalars.contains(where: Self.isCJKOrThaiScalar) {
            let nonWhitespaceScalars = raw.unicodeScalars.reduce(into: 0) { count, scalar in
                if !CharacterSet.whitespacesAndNewlines.contains(scalar) && !scalar.properties.isWhitespace {
                    count += 1
                }
            }
            return nonWhitespaceScalars <= 4
        }
        return true
    }

    private static func isCJKOrThaiScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x0E00...0x0E7F,   // Thai
             0x1100...0x11FF,   // Hangul Jamo
             0x3040...0x309F,   // Hiragana
             0x30A0...0x30FF,   // Katakana
             0x3100...0x312F,   // Bopomofo
             0x3130...0x318F,   // Hangul Compatibility Jamo
             0x31A0...0x31BF,   // Bopomofo Extended
             0x31F0...0x31FF,   // Katakana Phonetic Extensions
             0x3400...0x4DBF,   // CJK Extension A
             0x4E00...0x9FFF,   // CJK Unified Ideographs
             0xA960...0xA97F,   // Hangul Jamo Extended-A
             0xAC00...0xD7AF,   // Hangul Syllables
             0xD7B0...0xD7FF,   // Hangul Jamo Extended-B
             0xF900...0xFAFF,   // CJK Compatibility Ideographs
             0xFF66...0xFF9F,   // Halfwidth Katakana
             0x20000...0x2FA1F, // CJK Extensions B–F, I & Supplement
             0x30000...0x323AF: // CJK Extensions G–H
            return true
        default:
            return false
        }
    }

    func start(hints: [String] = []) {
        guard canStart else { return }
        guard var app = frontmostApp() else { fail("Focus an app with a text field before dictating."); return }
        app.hints = hints
        do {
            recorder.onBuffer = transcription.beginRecording(hints: hints)
            try recorder.start()
            generation = UUID(); committedGeneration = nil; context = app; state = .recording
            transcription.prewarm()
            if cleanupEnabled() { cleanup.prewarm() }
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
        state = .transcribing
        let token = generation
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
                let shortTranscript = Self.shouldSkipAsShortTranscript(raw, tone: tonePreset(context))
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
                        if error is MissingCleanupKeyError {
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
                    cleanupDuration = now() - cleanupStartedAt
                }
                guard isCurrent(token) else { return }
                lastTranscript = cleaned
                state = .inserting
                var pastedAt: TimeInterval?
                try await inserter.insert(cleaned, into: context, onPaste: {
                    self.committedGeneration = token
                    pastedAt = self.now()
                })
                let pasteCommitted = pastedAt != nil
                guard pasteCommitted || isCurrent(token) else { return }
                if generation == token { state = .idle }
                guard !isShuttingDown else { return }
                if state == .idle, let notice = cleanupStatus.fallbackNotice { onCleanupFallback?(notice) }
                let latency = DictationLatency(stt: sttDuration, cleanup: cleanupDuration,
                                               total: (pastedAt ?? now()) - releasedAt)
                Self.latencyLogger.info("\(latency.label, privacy: .public) · cleanup \(cleanupStatus.rawValue, privacy: .public)")
                onCompleted?(.init(raw: raw, cleaned: cleaned, app: context, timestamp: Date(),
                                   cleanupStatus: cleanupStatus, latency: latency))
            } catch {
                if isCurrent(token) { fail(error.localizedDescription) }
            }
        }
    }

    func cancel() {
        let wasIdleOrError = state == .idle || isError
        generation = UUID()
        committedGeneration = nil
        limit?.cancel(); limit = nil
        for task in work.values { task.cancel() }
        recorder.cancel(); recorder.onBuffer = nil; transcription.cancelRecording(); context = nil
        if !wasIdleOrError { state = .idle }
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
