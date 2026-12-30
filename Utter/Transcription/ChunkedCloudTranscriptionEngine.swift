import AVFoundation
import os

struct CloudTranscriptionOptions: Equatable, Sendable {
    var model: String
    var language: String
}

@MainActor protocol CloudAudioTranscribing: TranscriptionEngine {
    func transcribe(audio: Data, hints: [String]?) async throws -> String
    func transcribe(audio: Data, hints: [String]?, options: CloudTranscriptionOptions?) async throws -> String
    func transcribe(audioURL: URL, hints: [String]?, options: CloudTranscriptionOptions?) async throws -> String
}

extension CloudAudioTranscribing {
    func transcribe(audio: Data, hints: [String]?, options: CloudTranscriptionOptions?) async throws -> String {
        try await transcribe(audio: audio, hints: hints)
    }
    func transcribe(audioURL: URL, hints: [String]?, options: CloudTranscriptionOptions?) async throws -> String {
        try await transcribe(audioURL: audioURL, hints: hints)
    }
}

private enum CloudAudioFrame: @unchecked Sendable {
    case buffer(AVAudioPCMBuffer)
    case invalidFormat
}

@MainActor final class ChunkedCloudTranscriptionEngine: TranscriptionEngine {
    nonisolated static let maximumConcurrentUploads = 2
    private let settings: AppSettings
    private let transport: any CloudAudioTranscribing
    private var recording: (
        input: AsyncThrowingStream<CloudAudioFrame, Error>.Continuation,
        task: Task<String, Error>,
        options: CloudTranscriptionOptions
    )?

    init(settings: AppSettings, transport: any CloudAudioTranscribing) {
        self.settings = settings; self.transport = transport
    }
    func prewarm() { transport.prewarm() }

    func beginRecording(hints: [String]) -> AudioBufferHandler? {
        cancelRecording()
        guard settings.cloudLiveTranscription else { return nil }
        let options = CloudTranscriptionOptions(model: settings.sttModel, language: settings.sttLanguage)
        let (stream, continuation) = AsyncThrowingStream<CloudAudioFrame, Error>.makeStream(bufferingPolicy: .bufferingOldest(1024))
        let transport = self.transport
        let task = Task.detached(priority: .userInitiated) {
            try await Self.transcribe(stream, transport: transport, hints: hints, options: options)
        }
        recording = (continuation, task, options)
        return { buffer in
            let frame: CloudAudioFrame
            if buffer.format.sampleRate == Double(CloudAudioChunker.sampleRate),
               buffer.format.channelCount == 1,
               buffer.floatChannelData != nil {
                frame = .buffer(buffer)
            } else {
                frame = .invalidFormat
            }
            if case .dropped = continuation.yield(frame) {
                continuation.finish(throwing: UtterError.message("Cloud transcription could not keep up with the microphone."))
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
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw CancellationError()
                }
                try Task.checkCancellation()
                if (error as? UtterError)?.isPermanent == true {
                    throw error
                }
                // Retryable chunk failure invalidates the joined result. Retry the complete WAV once with snapshotted options.
                return try await transport.transcribe(audioURL: audioURL, hints: hints, options: current.options)
            }
        }
        try Task.checkCancellation()
        let options = CloudTranscriptionOptions(model: settings.sttModel, language: settings.sttLanguage)
        return try await transport.transcribe(audioURL: audioURL, hints: hints, options: options)
    }

    func cancelRecording() {
        recording?.input.finish()
        recording?.task.cancel()
        recording = nil
    }

    @MainActor private static func uploadChunk(
        index: Int,
        audio: Data,
        transport: any CloudAudioTranscribing,
        hints: [String],
        options: CloudTranscriptionOptions
    ) async throws -> (Int, String) {
        (index, try await transport.transcribe(audio: audio, hints: hints, options: options))
    }

    nonisolated private static func transcribe(
        _ frames: AsyncThrowingStream<CloudAudioFrame, Error>,
        transport: any CloudAudioTranscribing,
        hints: [String],
        options: CloudTranscriptionOptions
    ) async throws -> String {
        let firstError = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
        return try await withThrowingTaskGroup(of: (Int, String).self) { group in
            var chunker = CloudAudioChunker()
            var iterator = frames.makeAsyncIterator()
            var results: [Int: String] = [:]
            var index = 0, pending = 0
            var finished = false
            do {
                while !finished {
                    if let failed = firstError.withLock({ $0 }) {
                        throw failed
                    }
                    let chunks: [Data]
                    if let frame = try await iterator.next() {
                        switch frame {
                        case .buffer(let buffer):
                            if let ptr = buffer.floatChannelData?[0] {
                                chunks = chunker.append(UnsafeBufferPointer(start: ptr, count: Int(buffer.frameLength)))
                            } else {
                                chunks = []
                            }
                        case .invalidFormat:
                            throw UtterError.message("Cloud live transcription received an unsupported audio format.")
                        }
                    } else {
                        chunks = chunker.finish().map { [$0] } ?? []
                        finished = true
                    }
                    try Task.checkCancellation()
                    for audio in chunks {
                        if let failed = firstError.withLock({ $0 }) {
                            throw failed
                        }
                        // Allow the final post-release tail chunk to upload immediately without waiting
                        // an extra RTT behind earlier chunks.
                        if !finished, pending == maximumConcurrentUploads, let (completed, text) = try await group.next() {
                            results[completed] = text; pending -= 1
                        }
                        try Task.checkCancellation()
                        let chunkIndex = index
                        group.addTask {
                            do {
                                return try await Self.uploadChunk(
                                    index: chunkIndex,
                                    audio: audio,
                                    transport: transport,
                                    hints: hints,
                                    options: options
                                )
                            } catch {
                                firstError.withLock { if $0 == nil { $0 = error } }
                                throw error
                            }
                        }
                        index += 1; pending += 1
                    }
                }
                while let (completed, text) = try await group.next() {
                    results[completed] = text
                }
            } catch {
                group.cancelAll()
                throw error
            }
            return ChunkTranscriptJoiner.join(results.sorted { $0.key < $1.key }.map(\.value))
        }
    }
}
