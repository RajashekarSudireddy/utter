@preconcurrency import AVFoundation

/// Each recording owns its stream and task so cancelling one cannot finish the next.
final class RecordingAudioStream: @unchecked Sendable {
    let stream: AsyncThrowingStream<AVAudioPCMBuffer, Error>
    private let continuation: AsyncThrowingStream<AVAudioPCMBuffer, Error>.Continuation
    init(capacity: Int = 1024) {
        (stream, continuation) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(capacity))
    }
    func append(_ buffer: AVAudioPCMBuffer) {
        nonisolated(unsafe) let transferred = buffer
        if case .dropped = continuation.yield(transferred) {
            continuation.finish(throwing: UtterError.message("Apple live speech could not keep up with the microphone."))
        }
    }
    func finish() { continuation.finish() }
}

@MainActor final class SelectedTranscriptionEngine: TranscriptionEngine {
    private enum LocalOutcome {
        case text(String)
        case unavailable(AppleSpeechAvailability, notified: Bool)
    }

    private let settings: AppSettings
    private let apple: AppleSpeechProviding
    private let cloud: TranscriptionEngine
    private let hasCloudKey: () throws -> Bool
    var onNotice: ((String) -> Void)?
    private var recording: (audio: RecordingAudioStream, task: Task<LocalOutcome, Error>)?

    init(settings: AppSettings, apple: AppleSpeechProviding, cloud: TranscriptionEngine, hasCloudKey: @escaping () throws -> Bool) {
        self.settings = settings; self.apple = apple; self.cloud = cloud; self.hasCloudKey = hasCloudKey
    }

    private var canFallbackToCloud: Bool {
        settings.cloudFallbackEnabled && ((try? hasCloudKey()) == true)
    }

    var preferredLiveAudioFormat: AVAudioFormat? {
        guard settings.sttEngine == .onDevice, !canFallbackToCloud else { return nil }
        return apple.preferredLiveAudioFormat
    }

    func prewarm() {
        if settings.sttEngine == .onDevice {
            apple.prewarm(language: settings.sttLanguage)
        }
        guard (settings.sttEngine == .openRouter || settings.cloudFallbackEnabled),
              (try? hasCloudKey()) == true else { return }
        cloud.prewarm()
    }

    func beginRecording(hints: [String]) -> AudioBufferHandler? {
        cancelRecording()
        guard settings.sttEngine == .onDevice else { return cloud.beginRecording(hints: hints) }
        let audio = RecordingAudioStream()
        let language = settings.sttLanguage
        let task = Task<LocalOutcome, Error> { [apple, weak self] in
            let status = await apple.fastAvailability(language: language)
            try Task.checkCancellation()
            guard case .ready(let locale) = status else {
                audio.finish()
                var notified = false
                if self?.canFallbackToCloud == true, let notice = status.notice {
                    self?.onNotice?(notice)
                    notified = true
                }
                return .unavailable(status, notified: notified)
            }
            let transcript = try await apple.transcribe(buffers: audio.stream, locale: locale, hints: hints)
            return .text(transcript)
        }
        recording = (audio, task)
        return { audio.append($0) }
    }

    func transcribe(audioURL: URL, hints: [String]?) async throws -> String {
        let current = recording
        // Detach before awaiting: a cancelled result may unwind during the next recording.
        recording = nil
        if let current {
            current.audio.finish()
            do {
                let outcome = try await withTaskCancellationHandler {
                    try await current.task.value
                } onCancel: { current.task.cancel() }
                try Task.checkCancellation()
                switch outcome {
                case .text(let text):
                    return text
                case .unavailable(let status, let notified):
                    guard canFallbackToCloud else {
                        throw Self.unavailableError(for: status)
                    }
                    if !notified, let notice = status.notice { onNotice?(notice) }
                    return try await cloud.transcribe(audioURL: audioURL, hints: hints)
                }
            } catch {
                if error is CancellationError { throw error }
                try Task.checkCancellation()
                guard canFallbackToCloud else { throw error }
                onNotice?("Apple live speech failed. Using OpenRouter for this recording.")
                return try await cloud.transcribe(audioURL: audioURL, hints: hints)
            }
        }
        try Task.checkCancellation()
        if settings.sttEngine == .onDevice {
            let status = await apple.availability(language: settings.sttLanguage)
            try Task.checkCancellation()
            guard canFallbackToCloud else {
                throw Self.unavailableError(for: status)
            }
            if let notice = status.notice { onNotice?(notice) }
            return try await cloud.transcribe(audioURL: audioURL, hints: hints)
        }
        guard try hasCloudKey() else {
            throw UtterError.message("Add an OpenRouter key in Settings…, or choose on-device transcription and download speech assets.")
        }
        return try await cloud.transcribe(audioURL: audioURL, hints: hints)
    }

    private static func unavailableError(for status: AppleSpeechAvailability) -> UtterError {
        switch status {
        case .needsDownload:
            return .message("On-device speech assets are not installed. Download speech assets for your language in Settings…, then try again.")
        case .unavailable(let reason):
            return .message(reason)
        case .ready:
            return .message("On-device speech could not transcribe.")
        }
    }

    func cancelRecording() {
        recording?.audio.finish()
        recording?.task.cancel()
        recording = nil
        cloud.cancelRecording()
    }
}
