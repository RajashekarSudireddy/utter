import AVFoundation

/// Each recording owns its stream and task so cancelling one cannot finish the next.
final class RecordingAudioStream: @unchecked Sendable {
    let stream: AsyncThrowingStream<AVAudioPCMBuffer, Error>
    private let continuation: AsyncThrowingStream<AVAudioPCMBuffer, Error>.Continuation
    init(capacity: Int = 256) {
        (stream, continuation) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(capacity))
    }
    func append(_ buffer: AVAudioPCMBuffer) {
        if case .dropped = continuation.yield(buffer) {
            continuation.finish(throwing: UtterError.message("Apple live speech could not keep up with the microphone."))
        }
    }
    func finish() { continuation.finish() }
}

@MainActor final class SelectedTranscriptionEngine: TranscriptionEngine {
    private let settings: AppSettings
    private let apple: AppleSpeechProviding
    private let cloud: TranscriptionEngine
    private let hasCloudKey: () throws -> Bool
    var onNotice: ((String) -> Void)?
    private var recording: (audio: RecordingAudioStream, task: Task<String?, Error>)?

    init(settings: AppSettings, apple: AppleSpeechProviding, cloud: TranscriptionEngine, hasCloudKey: @escaping () throws -> Bool) {
        self.settings = settings; self.apple = apple; self.cloud = cloud; self.hasCloudKey = hasCloudKey
    }
    func prewarm() { if (try? hasCloudKey()) == true { cloud.prewarm() } }
    func beginRecording(hints: [String]) -> AudioBufferHandler? {
        cancelRecording()
        guard settings.sttEngine == .onDevice else { return cloud.beginRecording(hints: hints) }
        let audio = RecordingAudioStream()
        let language = settings.sttLanguage
        let task = Task<String?, Error> { [apple, weak self] in
            let status = await apple.availability(language: language)
            try Task.checkCancellation()
            guard case .ready(let locale) = status else {
                audio.finish()
                if (try? self?.hasCloudKey()) == true, let notice = status.notice { self?.onNotice?(notice) }
                return nil
            }
            return try await apple.transcribe(buffers: audio.stream, locale: locale, hints: hints)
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
                let text = try await withTaskCancellationHandler {
                    try await current.task.value
                } onCancel: { current.task.cancel() }
                try Task.checkCancellation()
                if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
                if text != nil, try hasCloudKey() { onNotice?("Apple speech returned no text. Using OpenRouter.") }
            } catch {
                try Task.checkCancellation()
                if (try? hasCloudKey()) == true { onNotice?("Apple live speech failed. Using OpenRouter for this recording.") }
            }
        }
        try Task.checkCancellation()
        guard try hasCloudKey() else {
            let message = settings.sttEngine == .onDevice
                ? "On-device speech could not transcribe. Download speech assets for your language in Setup or Settings, then try again. You can also add an OpenRouter key for cloud fallback."
                : "Add an OpenRouter key in Setup or Settings, or choose on-device transcription and download speech assets."
            throw UtterError.message(message)
        }
        return try await cloud.transcribe(audioURL: audioURL, hints: hints)
    }
    func cancelRecording() {
        recording?.audio.finish()
        recording?.task.cancel()
        recording = nil
        cloud.cancelRecording()
    }
}
