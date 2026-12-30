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
    private static let latencyLogger = Logger(subsystem: "com.rajashekar.utter", category: "latency")
    private static let cleanupLogger = Logger(subsystem: "com.rajashekar.utter", category: "cleanup")
    private nonisolated static let fillerWords: Set<String> = ["um", "uh", "erm", "er", "ah", "hmm"]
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

    nonisolated static func containsNonLatinScript(_ raw: String) -> Bool {
        // Pure-ASCII fast path avoids UnicodeScalar decoding on typical English text.
        if !raw.utf8.contains(where: { $0 >= 0x80 }) { return false }
        return raw.unicodeScalars.contains { scalar in
            if scalar.isASCII { return false }
            guard scalar.properties.isAlphabetic
                || scalar.properties.generalCategory == .nonspacingMark
                || scalar.properties.generalCategory == .spacingMark else {
                return false
            }
            // Latin-1 Supplement, Latin Extended-A/B, and Latin Extended Additional.
            if (0x00C0...0x024F).contains(scalar.value) || (0x1E00...0x1EFF).contains(scalar.value) {
                return false
            }
            return true
        }
    }

    nonisolated static func requiresEnglishTranslation(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // Single pass for any non-ASCII alphabetic or combining-mark scalar (covers both non-Latin scripts and accented Latin).
        if trimmed.utf8.contains(where: { $0 >= 0x80 }) {
            let hasNonASCIIWordScalar = trimmed.unicodeScalars.contains { scalar in
                guard !scalar.isASCII else { return false }
                if scalar.properties.isAlphabetic { return true }
                let category = scalar.properties.generalCategory
                return category == .nonspacingMark || category == .spacingMark
            }
            if hasNonASCIIWordScalar { return true }
        }
        var filteredWords: [String] = []
        filteredWords.reserveCapacity(16)
        for token in trimmed.split(whereSeparator: \.isWhitespace) {
            let word = token.trimmingCharacters(in: .punctuationCharacters).lowercased()
            if !word.isEmpty && !fillerWords.contains(word) {
                filteredWords.append(word)
                if filteredWords.count >= 40 { break }
            }
        }
        guard filteredWords.count >= 2 else { return false }
        let hypotheses = SharedLanguageRecognizer.shared.hypotheses(for: filteredWords.joined(separator: " "))
        if let (lang, score) = hypotheses.max(by: { $0.value < $1.value }),
           lang != .english,
           lang != .undetermined,
           score >= 0.30,
           (hypotheses[.english] ?? 0) < 0.22 {
            return true
        }
        return false
    }

    static func shouldSkipAsShortTranscript(_ raw: String, tone: TonePreset, needsTranslation: Bool? = nil) -> Bool {
        if tone == .code { return false }
        if needsTranslation ?? requiresEnglishTranslation(raw) { return false }
        var wordCount = 0
        for _ in raw.split(whereSeparator: \.isWhitespace) {
            wordCount += 1
            if wordCount > 3 { return false }
        }
        return true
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
        await inserter.waitForPendingRestore()
    }
    func dismissError() { if isError { state = .idle } }
    private var isError: Bool { if case .error = state { true } else { false } }
    private func isCurrent(_ token: UUID) -> Bool { generation == token && !Task.isCancelled }
    private func fail(_ message: String) { state = .error(message) }
}
