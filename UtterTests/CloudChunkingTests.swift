import AVFoundation
import Testing
@testable import Utter

private func speechAndPause(level: Float = 0.2) -> [Float] {
    [Float](repeating: level, count: 32_000) + [Float](repeating: 0, count: 5600)
}
private func cloudBuffer(_ samples: [Float]) throws -> AVAudioPCMBuffer {
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
    buffer.frameLength = buffer.frameCapacity
    for (index, sample) in samples.enumerated() { buffer.floatChannelData?[0][index] = sample }
    return buffer
}
private func frameCount(_ wav: Data) -> Int { (wav.count - 44) / 2 }

struct CloudAudioChunkerTests {
    @Test func pauseRequires350msDropsSilenceTailAndPadsShortSpeechTail() {
        var chunker = CloudAudioChunker()
        #expect(chunker.append([Float](repeating: 0.2, count: 32_000)).isEmpty)
        #expect(chunker.append([Float](repeating: 0, count: 5599)).isEmpty)
        let chunks = chunker.append([0])
        #expect(chunks.map(frameCount) == [37_600])
        #expect(chunker.finish() == nil)
        // Pure silence tail after chunk boundary must be dropped, never uploaded!
        #expect(chunker.append([Float](repeating: 0, count: 800)).isEmpty)
        #expect(chunker.finish() == nil)
        // Short speech tail (< 0.15s) must be padded to 0.15s (2,400 samples) to avoid HTTP 400 audio_too_short.
        #expect(chunker.append([Float](repeating: 0.2, count: 17)).isEmpty)
        #expect(chunker.finish().map(frameCount) == CloudAudioChunker.minimumUploadSamples)
    }

    @Test func earlyPauseWaitsForMinimumTwoSecondsAndSpeechResetsQuietWindow() {
        var chunker = CloudAudioChunker()
        #expect(chunker.append([Float](repeating: 0.2, count: 8000)).isEmpty)
        #expect(chunker.append([Float](repeating: 0, count: 23_840)).isEmpty)
        #expect(chunker.append([Float](repeating: 0, count: 160)).map(frameCount) == [32_000])
        #expect(chunker.append([Float](repeating: 0.2, count: 32_000)).isEmpty)
        #expect(chunker.append([Float](repeating: 0, count: 5440)).isEmpty)
        #expect(chunker.append([Float](repeating: 0.2, count: 160)).isEmpty)
        #expect(chunker.append([Float](repeating: 0, count: 5440)).isEmpty)
        #expect(chunker.append([Float](repeating: 0, count: 160)).count == 1)
    }

    @Test func moderateRoomNoiseStillClosesPausesAndDropsTrailingRoomNoise() {
        var chunker = CloudAudioChunker()
        // Speech at -15 dBFS followed by 350ms pause in -30.5 dBFS (0.03) moderate room noise.
        #expect(chunker.append([Float](repeating: 0.18, count: 32_000)).isEmpty)
        let chunks = chunker.append([Float](repeating: 0.03, count: 5600))
        #expect(chunks.map(frameCount) == [37_600])
        // Trailing room noise before hotkey release is dropped instead of uploaded.
        #expect(chunker.append([Float](repeating: 0.03, count: 4800)).isEmpty)
        #expect(chunker.finish() == nil)
    }

    @Test(arguments: [Float(0), Float(0.001), Float(0.2)])
    func continuousAudioSplitsAt15SecondsAndHandlesTailBySpeechPresence(level: Float) {
        var chunker = CloudAudioChunker()
        let chunks = chunker.append([Float](repeating: level, count: 240_000 + 123))
        #expect(chunks.map(frameCount) == [240_000])
        if level >= 0.1 {
            #expect(chunker.finish().map(frameCount) == CloudAudioChunker.minimumUploadSamples)
        } else {
            #expect(chunker.finish() == nil)
        }
    }

    @Test func encodedChunksAreReadable16BitMono16kWAV() throws {
        var chunker = CloudAudioChunker()
        _ = chunker.append([Float](repeating: 0.25, count: 1000))
        let tail = chunker.finish()
        let wav = try #require(tail)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("utter-cloud-codec-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try wav.write(to: url)
        let file = try AVAudioFile(forReading: url)
        #expect(file.length == AVAudioFramePosition(CloudAudioChunker.minimumUploadSamples))
        #expect(file.fileFormat.sampleRate == 16_000)
        #expect(file.fileFormat.channelCount == 1)
        #expect(file.fileFormat.streamDescription.pointee.mBitsPerChannel == 16)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(CloudAudioChunker.minimumUploadSamples)))
        try file.read(into: buffer)
        let value = try #require(buffer.floatChannelData?[0][999])
        let padded = try #require(buffer.floatChannelData?[0][1000])
        #expect(abs(value - 0.25) < 0.0001)
        #expect(abs(padded) < 0.0001)
    }

    @Test func orderedJoinDeduplicatesBoundaryWordsAndAvoidsSpacesBetweenCJK() {
        #expect(ChunkTranscriptJoiner.join([" Hello brave world. ", "BRAVE world again\n today", "", "today is good"]) == "Hello brave world. again today is good")
        #expect(ChunkTranscriptJoiner.join(["one two", "three four"]) == "one two three four")
        #expect(ChunkTranscriptJoiner.join(["", " \n"]) == "")
        #expect(ChunkTranscriptJoiner.join(["try try again", "again"]) == "try try again")
        #expect(ChunkTranscriptJoiner.join(["你好世界", "今天天气很好"]) == "你好世界今天天气很好")
        #expect(ChunkTranscriptJoiner.join(["今日はいい天気ですね。", "明日も晴れるかな。"]) == "今日はいい天気ですね。明日も晴れるかな。")
        #expect(ChunkTranscriptJoiner.join(["สวัสดี", "ครับ"]) == "สวัสดีครับ")
        #expect(ChunkTranscriptJoiner.join(["안녕하세요", "반갑습니다"]) == "안녕하세요 반갑습니다")
    }
}

@MainActor private final class ControlledCloudTransport: CloudAudioTranscribing {
    var chunks: [Data] = []
    var chunkHints: [[String]?] = []
    var chunkOptions: [CloudTranscriptionOptions?] = []
    var files: [URL] = []
    var fileHints: [String]?
    var fileOptions: [CloudTranscriptionOptions?] = []
    var active = 0, maximumActive = 0
    var suspended = false
    var failedChunks: Set<Int> = []
    var chunkError: (any Error)?
    var fileFails = false
    var replies = ["hello brave world", "world again"]
    var chunkIDs: [Data: Int] = [:]
    var continuations: [Int: CheckedContinuation<String, Error>] = [:]

    func transcribe(audio: Data, hints: [String]?) async throws -> String {
        try await transcribe(audio: audio, hints: hints, options: nil)
    }

    func transcribe(audio: Data, hints: [String]?, options: CloudTranscriptionOptions?) async throws -> String {
        let index = chunkIDs[audio] ?? chunks.count
        chunks.append(audio); chunkHints.append(hints); chunkOptions.append(options)
        active += 1; maximumActive = max(maximumActive, active)
        defer { active -= 1 }
        try Task.checkCancellation()
        if failedChunks.contains(index) {
            throw chunkError ?? UtterError.message("Chunk failed")
        }
        if !suspended { return replies[index % replies.count] }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuations[index] = $0 }
        } onCancel: {
            Task { @MainActor in self.continuations.removeValue(forKey: index)?.resume(throwing: CancellationError()) }
        }
    }
    func complete(_ index: Int, text: String) { continuations.removeValue(forKey: index)?.resume(returning: text) }
    func transcribe(audioURL: URL, hints: [String]?) async throws -> String {
        try await transcribe(audioURL: audioURL, hints: hints, options: nil)
    }
    func transcribe(audioURL: URL, hints: [String]?, options: CloudTranscriptionOptions?) async throws -> String {
        files.append(audioURL); fileHints = hints; fileOptions.append(options)
        if fileFails { throw UtterError.message("Whole recording failed") }
        return "whole recording result"
    }
}

@MainActor private final class CloudTestApple: AppleSpeechProviding {
    var ready = true
    func availability(language: String) async -> AppleSpeechAvailability {
        ready ? .ready(Locale(identifier: "en-US")) : .unavailable("Unsupported")
    }
    func install(language: String, onProgress: (Progress) -> Void) async throws {}
    func transcribe(buffers: AsyncThrowingStream<AVAudioPCMBuffer, Error>, locale: Locale, hints: [String]) async throws -> String {
        for try await _ in buffers {}
        return "apple result"
    }
}

@MainActor private final class CloudTestRecorder: AudioRecording {
    var onBuffer: AudioBufferHandler?
    func start() throws { onBuffer?(try cloudBuffer(speechAndPause())) }
    func stop() throws -> URL {
        onBuffer?(try cloudBuffer([Float](repeating: 0.2, count: 3200)))
        return URL(fileURLWithPath: "/tmp/full-cloud-test.wav")
    }
    func cancel() {}
}
@MainActor private final class CloudTestInserter: TextInserting {
    func insert(_ text: String, into app: DictationContext, onPaste: () -> Void) async throws { onPaste() }
}

@MainActor struct CloudChunkingTests {
    private let fullFile = URL(fileURLWithPath: "/tmp/full-cloud-test.wav")
    private func settings() throws -> AppSettings {
        let name = "utter-cloud-tests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        let settings = AppSettings(defaults: defaults)
        defaults.removePersistentDomain(forName: name)
        settings.sttEngine = .openRouter
        return settings
    }
    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<1000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("Timed out waiting for cloud chunk uploads")
    }

    @Test func uploadsDuringRecordingAndSendsOnlyShortTailOnRelease() async throws {
        let settings = try settings(), transport = ControlledCloudTransport()
        let engine = ChunkedCloudTranscriptionEngine(settings: settings, transport: transport)
        let callback = try #require(engine.beginRecording(hints: ["Utter"]))
        callback(try cloudBuffer(speechAndPause()))
        await settle { transport.chunks.count == 1 }
        #expect(transport.files.isEmpty)
        callback(try cloudBuffer([Float](repeating: 0.2, count: 3200)))
        let text = try await engine.transcribe(audioURL: fullFile, hints: ["Utter"])
        #expect(text == "hello brave world again")
        #expect(transport.chunks.map(frameCount) == [37_600, 3200])
        #expect(transport.chunkHints == [["Utter"], ["Utter"]])
        #expect(transport.files.isEmpty)
    }

    @Test func boundsConcurrencyToTwoAndJoinsOutOfOrderResponsesInRecordingOrder() async throws {
        let settings = try settings(), transport = ControlledCloudTransport()
        transport.suspended = true
        let engine = ChunkedCloudTranscriptionEngine(settings: settings, transport: transport)
        let callback = try #require(engine.beginRecording(hints: []))
        var samples: [Float] = []
        for index in 0..<5 {
            let segment = speechAndPause(level: Float(index + 1) / 10)
            var chunker = CloudAudioChunker()
            let wav = try #require(chunker.append(segment).first)
            transport.chunkIDs[wav] = index
            samples.append(contentsOf: segment)
        }
        callback(try cloudBuffer(samples))
        await settle { transport.chunks.count >= 2 }
        #expect(transport.chunks.count == 2)
        transport.complete(1, text: "second")
        await settle { transport.chunks.count >= 3 }
        #expect(transport.active == 2)
        transport.complete(0, text: "first")
        let result = Task { try await engine.transcribe(audioURL: fullFile, hints: nil) }
        for (index, text) in [(2, "third"), (3, "fourth"), (4, "fifth")] {
            await settle { transport.continuations[index] != nil }
            transport.complete(index, text: text)
        }
        #expect(try await result.value == "first second third fourth fifth")
        #expect(transport.maximumActive == ChunkedCloudTranscriptionEngine.maximumConcurrentUploads)
        #expect(transport.files.isEmpty)
    }

    @Test(arguments: [false, true])
    func chunkFailureRetriesWholeFileExactlyOnceAndDoesNotUsePartialText(fileFails: Bool) async throws {
        let settings = try settings(), transport = ControlledCloudTransport()
        transport.failedChunks = [0]; transport.fileFails = fileFails
        let engine = ChunkedCloudTranscriptionEngine(settings: settings, transport: transport)
        engine.beginRecording(hints: ["Utter"])?(try cloudBuffer(speechAndPause()))
        await settle { transport.chunks.count == 1 }
        do {
            let result = try await engine.transcribe(audioURL: fullFile, hints: ["Utter"])
            #expect(!fileFails)
            #expect(result == "whole recording result")
        } catch { #expect(fileFails && error.localizedDescription == "Whole recording failed") }
        #expect(transport.files == [fullFile])
        #expect(transport.fileHints == ["Utter"])
    }

    @Test func disabledSettingUsesSingleFullFileAndPersists() async throws {
        let name = "utter-cloud-persist-\(UUID())", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults), transport = ControlledCloudTransport()
        #expect(settings.cloudLiveTranscription)
        settings.cloudLiveTranscription = false
        #expect(!AppSettings(defaults: defaults).cloudLiveTranscription)
        let engine = ChunkedCloudTranscriptionEngine(settings: settings, transport: transport)
        #expect(engine.beginRecording(hints: []) == nil)
        #expect(try await engine.transcribe(audioURL: fullFile, hints: nil) == "whole recording result")
        #expect(transport.chunks.isEmpty)
        #expect(transport.files == [fullFile])
    }

    @Test(arguments: [false, true])
    func cancellationStopsUploadsAndNeverRetriesWholeFile(afterRelease: Bool) async throws {
        let settings = try settings(), transport = ControlledCloudTransport()
        transport.suspended = true
        let engine = ChunkedCloudTranscriptionEngine(settings: settings, transport: transport)
        engine.beginRecording(hints: [])?(try cloudBuffer(speechAndPause()))
        await settle { transport.active == 1 }
        if afterRelease {
            let result = Task { try await engine.transcribe(audioURL: fullFile, hints: nil) }
            result.cancel()
            _ = await result.result
        } else { engine.cancelRecording() }
        await settle { transport.active == 0 }
        #expect(transport.files.isEmpty)
    }

    @Test(arguments: [401, 402, 403])
    func permanentHTTPErrorsDoNotRetryFullWAV(status: Int) async throws {
        let settings = try settings(), transport = ControlledCloudTransport()
        transport.failedChunks = [0]
        do {
            try OpenRouterRequestBuilder.validate(status, data: Data(#"{"error":{"message":"Forbidden"}}"#.utf8))
            Issue.record("Expected permanent error")
        } catch {
            transport.chunkError = error
        }
        let engine = ChunkedCloudTranscriptionEngine(settings: settings, transport: transport)
        engine.beginRecording(hints: ["Utter"])?(try cloudBuffer(speechAndPause()))
        await settle { transport.chunks.count == 1 }
        do {
            _ = try await engine.transcribe(audioURL: fullFile, hints: ["Utter"])
            Issue.record("Expected permanent chunk error to surface without full-file retry")
        } catch {
            #expect((error as? UtterError)?.isPermanent == true)
        }
        #expect(transport.chunks.count == 1)
        #expect(transport.files.isEmpty)
    }

    @Test func snapshotsModelAndLanguageAtRecordingStartAcrossChunksAndFallback() async throws {
        let settings = try settings(), transport = ControlledCloudTransport()
        settings.sttModel = "openai/gpt-4o-mini-transcribe"
        settings.sttLanguage = "ja"
        let engine = ChunkedCloudTranscriptionEngine(settings: settings, transport: transport)
        let callback = try #require(engine.beginRecording(hints: []))
        // Mutate live settings mid-recording: active recording must keep snapshotted model & language.
        settings.sttModel = "deepgram/nova-3"
        settings.sttLanguage = "fr"
        callback(try cloudBuffer(speechAndPause()))
        await settle { transport.chunks.count == 1 }
        callback(try cloudBuffer([Float](repeating: 0.2, count: 3200)))
        _ = try await engine.transcribe(audioURL: fullFile, hints: nil)
        let expected = CloudTranscriptionOptions(model: "openai/gpt-4o-mini-transcribe", language: "ja")
        #expect(transport.chunkOptions == [expected, expected])

        // Also verify retryable chunk failure uses snapshotted options on full-WAV retry:
        let retryTransport = ControlledCloudTransport()
        retryTransport.failedChunks = [0]
        settings.sttModel = "openai/gpt-4o-mini-transcribe"
        settings.sttLanguage = "de"
        let retryEngine = ChunkedCloudTranscriptionEngine(settings: settings, transport: retryTransport)
        retryEngine.beginRecording(hints: [])?(try cloudBuffer(speechAndPause()))
        settings.sttModel = "deepgram/nova-3"
        settings.sttLanguage = "es"
        await settle { retryTransport.chunks.count == 1 }
        _ = try await retryEngine.transcribe(audioURL: fullFile, hints: nil)
        #expect(retryTransport.fileOptions == [CloudTranscriptionOptions(model: "openai/gpt-4o-mini-transcribe", language: "de")])
    }

    @Test(arguments: [false, true])
    func appleSelectionNeverStartsCloudChunksIncludingAppleFallback(ready: Bool) async throws {
        let settings = try settings(), transport = ControlledCloudTransport(), apple = CloudTestApple()
        settings.sttEngine = .onDevice; settings.cloudFallbackEnabled = true; apple.ready = ready
        let cloud = ChunkedCloudTranscriptionEngine(settings: settings, transport: transport)
        let selected = SelectedTranscriptionEngine(settings: settings, apple: apple, cloud: cloud, hasCloudKey: { true })
        selected.beginRecording(hints: [])?(try cloudBuffer(speechAndPause()))
        let result = try await selected.transcribe(audioURL: fullFile, hints: nil)
        #expect(result == (ready ? "apple result" : "whole recording result"))
        #expect(transport.chunks.isEmpty)
        #expect(transport.files.count == (ready ? 0 : 1))
    }

    @Test func pipelineRecordsCloudReleaseSTTSecondsAfterLiveWork() async throws {
        let settings = try settings(), transport = ControlledCloudTransport()
        let engine = ChunkedCloudTranscriptionEngine(settings: settings, transport: transport)
        var clock: TimeInterval = 0
        let pipeline = DictationPipeline(recorder: CloudTestRecorder(), transcription: engine,
            cleanup: PassthroughCleanupEngine(), inserter: CloudTestInserter(), removeFile: { _ in }, now: { clock }) {
                .init(bundleID: "test", appName: "Test", processID: 1)
            }
        var completed: DictationCompleted?
        pipeline.onCompleted = { completed = $0 }
        pipeline.start()
        await settle { transport.chunks.count == 1 }
        clock = 10; pipeline.stop(); clock = 11
        await settle { completed != nil }
        #expect(completed?.latency?.stt == 1)
        #expect(completed?.latency?.total == 1)
        #expect(completed?.raw == "hello brave world again")
        #expect(transport.files.isEmpty)
    }
}
