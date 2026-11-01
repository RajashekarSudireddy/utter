import AVFoundation

@MainActor protocol CloudAudioTranscribing: TranscriptionEngine {
    func transcribe(audio: Data, hints: [String]?) async throws -> String
}

@MainActor final class ChunkedCloudTranscriptionEngine: TranscriptionEngine {
    static let maximumConcurrentUploads = 2
    private let settings: AppSettings
    private let transport: CloudAudioTranscribing
    private var recording: (input: AsyncThrowingStream<AVAudioPCMBuffer, Error>.Continuation, task: Task<String, Error>)?

    init(settings: AppSettings, transport: CloudAudioTranscribing) {
        self.settings = settings; self.transport = transport
    }
    func prewarm() { transport.prewarm() }

    func beginRecording(hints: [String]) -> AudioBufferHandler? {
        cancelRecording()
        guard settings.cloudLiveTranscription else { return nil }
        let input = AsyncThrowingStream<AVAudioPCMBuffer, Error>.makeStream(bufferingPolicy: .bufferingOldest(256))
        let task = Task { [transport] in try await Self.transcribe(input.stream, transport: transport, hints: hints) }
        recording = (input.continuation, task)
        return { buffer in
            if case .dropped = input.continuation.yield(buffer) {
                input.continuation.finish(throwing: UtterError.message("Cloud transcription could not keep up with the microphone."))
            }
        }
    }

    func transcribe(audioURL: URL, hints: [String]?) async throws -> String {
        let current = recording
        recording = nil
        if let current {
            // AudioRecorder.stop() has already drained the final microphone callback.
            current.input.finish()
            do {
                let text = try await withTaskCancellationHandler {
                    try await current.task.value
                } onCancel: { current.task.cancel() }
                try Task.checkCancellation()
                return text
            } catch {
                try Task.checkCancellation()
                // Any failed chunk invalidates the joined result. Retry the complete WAV once.
            }
        }
        try Task.checkCancellation()
        return try await transport.transcribe(audioURL: audioURL, hints: hints)
    }

    func cancelRecording() {
        recording?.input.finish()
        recording?.task.cancel()
        recording = nil
    }

    private static func transcribe(_ buffers: AsyncThrowingStream<AVAudioPCMBuffer, Error>,
                                   transport: CloudAudioTranscribing, hints: [String]) async throws -> String {
        try await withThrowingTaskGroup(of: (Int, String).self) { group in
            var chunker = CloudAudioChunker()
            var iterator = buffers.makeAsyncIterator()
            var results: [Int: String] = [:]
            var index = 0, pending = 0
            var finished = false
            while !finished {
                let chunks: [Data]
                if let buffer = try await iterator.next() {
                    guard buffer.format.sampleRate == Double(CloudAudioChunker.sampleRate),
                          buffer.format.channelCount == 1, let samples = buffer.floatChannelData?[0] else {
                        throw UtterError.message("Cloud live transcription received an unsupported audio format.")
                    }
                    chunks = chunker.append(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))
                } else {
                    chunks = chunker.finish().map { [$0] } ?? []
                    finished = true
                }
                try Task.checkCancellation()
                for audio in chunks {
                    if pending == maximumConcurrentUploads, let (completed, text) = try await group.next() {
                        results[completed] = text; pending -= 1
                    }
                    try Task.checkCancellation()
                    let chunkIndex = index
                    group.addTask { @MainActor in
                        (chunkIndex, try await transport.transcribe(audio: audio, hints: hints))
                    }
                    index += 1; pending += 1
                }
            }
            while let (completed, text) = try await group.next() { results[completed] = text }
            return ChunkTranscriptJoiner.join(results.sorted { $0.key < $1.key }.map(\.value))
        }
    }
}
