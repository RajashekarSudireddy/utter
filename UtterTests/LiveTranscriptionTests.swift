import AVFoundation
import Testing
import os
@testable import Utter

@MainActor private final class FakeAppleSpeech: AppleSpeechProviding {
    var status: AppleSpeechAvailability = .ready(Locale(identifier: "en-US"))
    var calls = 0
    var languages: [String] = []
    var hints: [String] = []
    var frames = 0
    var finished = false
    var fail = false
    var installFails = false
    func availability(language: String) async -> AppleSpeechAvailability { languages.append(language); return status }
    func install(language: String, onProgress: (Progress) -> Void) async throws {
        let progress = Progress(totalUnitCount: 100)
        onProgress(progress)
        if installFails { throw UtterError.message("Offline") }
        progress.completedUnitCount = 100
        status = .ready(Locale(identifier: "en-US"))
    }
    func transcribe(buffers: AsyncThrowingStream<AVAudioPCMBuffer, Error>, locale: Locale, hints: [String]) async throws -> String {
        calls += 1; self.hints = hints
        for try await buffer in buffers { frames += Int(buffer.frameLength) }
        try Task.checkCancellation()
        if fail { throw UtterError.message("Speech failed") }
        finished = true
        return "a live final transcript"
    }
}

@MainActor private final class FakeCloudSpeech: TranscriptionEngine {
    var calls = 0
    var hints: [String]?
    func transcribe(audioURL: URL, hints: [String]?) async throws -> String {
        calls += 1; self.hints = hints
        return "cloud fallback"
    }
}

@MainActor private final class LiveRecorder: AudioRecording {
    var onBuffer: AudioBufferHandler?
    let buffer: AVAudioPCMBuffer
    var stopped = false
    init() throws { buffer = try testBuffer() }
    func start() throws { onBuffer?(buffer) }
    func stop() throws -> URL {
        onBuffer?(buffer) // Simulates the writer's drained resampler tail.
        stopped = true
        return URL(fileURLWithPath: "/tmp/fake-live.wav")
    }
    func cancel() {}
}
@MainActor private final class LiveCleanup: CleanupEngine {
    let check: () -> Void
    init(check: @escaping () -> Void) { self.check = check }
    func clean(_ rawText: String, context: DictationContext) async throws -> String { check(); return rawText }
}
@MainActor private final class LiveInserter: TextInserting {
    var text: String?
    func insert(_ text: String, into app: DictationContext, onPaste: () -> Void) async throws { self.text = text; onPaste() }
}

private func testBuffer() throws -> AVAudioPCMBuffer {
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600))
    buffer.frameLength = 1600
    buffer.floatChannelData?[0].initialize(repeating: 0.25, count: 1600)
    return buffer
}

@MainActor struct LiveTranscriptionTests {
    private func settings() throws -> AppSettings {
        let name = "utter-live-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        return AppSettings(defaults: defaults)
    }
    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<1000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("Timed out waiting for live transcription")
    }

    @Test func consumesWhileSpeakingAndFinalizesTailBeforeCleanupAndRecordsSTTTime() async throws {
        let settings = try settings(), apple = FakeAppleSpeech(), cloud = FakeCloudSpeech()
        let engine = SelectedTranscriptionEngine(settings: settings, apple: apple, cloud: cloud, hasCloudKey: { true })
        let recorder = try LiveRecorder(), inserter = LiveInserter()
        var clock: TimeInterval = 0
        let cleanup = LiveCleanup {
            #expect(recorder.stopped)
            #expect(apple.finished)
            #expect(apple.frames == 3200)
            clock = 12
        }
        let pipeline = DictationPipeline(recorder: recorder, transcription: engine, cleanup: cleanup, inserter: inserter,
            removeFile: { _ in }, now: { clock }) { .init(bundleID: "test", appName: "Test", processID: 1) }
        var completed: DictationCompleted?
        pipeline.onCompleted = { completed = $0 }
        pipeline.start(hints: ["Utter"])
        await settle { apple.frames == 1600 }
        #expect(!apple.finished)
        clock = 10
        pipeline.stop()
        clock = 11
        await settle { completed != nil }
        #expect(inserter.text == "a live final transcript")
        #expect(apple.hints == ["Utter"])
        #expect(cloud.calls == 0)
        #expect(completed?.latency?.stt == 1)
        #expect(completed?.latency?.cleanup == 1)
        #expect(completed?.latency?.total == 2)
    }

    @Test(arguments: [AppleSpeechAvailability.needsDownload(Locale(identifier: "en-US")), .unavailable("Unsupported locale.")])
    func missingAssetsAndUnsupportedLocaleFallBackWithNotice(status: AppleSpeechAvailability) async throws {
        let settings = try settings(), apple = FakeAppleSpeech(), cloud = FakeCloudSpeech()
        settings.sttLanguage = "en"; apple.status = status
        let engine = SelectedTranscriptionEngine(settings: settings, apple: apple, cloud: cloud, hasCloudKey: { true })
        var notice: String?
        engine.onNotice = { notice = $0 }
        engine.beginRecording(hints: [])?(try testBuffer())
        let result = try await engine.transcribe(audioURL: URL(fileURLWithPath: "/tmp/fake.wav"), hints: ["Utter"])
        #expect(result == "cloud fallback")
        #expect(cloud.calls == 1)
        #expect(cloud.hints == ["Utter"])
        #expect(apple.calls == 0)
        #expect(apple.languages == ["en"])
        #expect(notice?.contains("Using OpenRouter") == true)
    }

    @Test(arguments: [AppleSpeechAvailability.needsDownload(Locale(identifier: "en-US")), .unavailable("Unsupported language")])
    func noKeyNeverUploadsAndExplainsHowToDownload(status: AppleSpeechAvailability) async throws {
        let settings = try settings(), apple = FakeAppleSpeech(), cloud = FakeCloudSpeech()
        apple.status = status
        let engine = SelectedTranscriptionEngine(settings: settings, apple: apple, cloud: cloud, hasCloudKey: { false })
        var notice: String?
        engine.onNotice = { notice = $0 }
        engine.beginRecording(hints: [])?(try testBuffer())
        do {
            _ = try await engine.transcribe(audioURL: URL(fileURLWithPath: "/tmp/fake.wav"), hints: nil)
            Issue.record("Expected download guidance")
        } catch { #expect(error.localizedDescription.contains("Download speech assets")) }
        #expect(cloud.calls == 0)
        #expect(notice == nil)
    }

    @Test func noKeyStillTranscribesOnDevice() async throws {
        let settings = try settings(), apple = FakeAppleSpeech(), cloud = FakeCloudSpeech()
        let engine = SelectedTranscriptionEngine(settings: settings, apple: apple, cloud: cloud, hasCloudKey: { false })
        engine.beginRecording(hints: [])?(try testBuffer())
        #expect(try await engine.transcribe(audioURL: URL(fileURLWithPath: "/tmp/fake.wav"), hints: nil) == "a live final transcript")
        #expect(cloud.calls == 0)
    }

    @Test func explicitCloudDoesNotStartApple() async throws {
        let settings = try settings(), apple = FakeAppleSpeech(), cloud = FakeCloudSpeech()
        settings.sttEngine = .openRouter
        let engine = SelectedTranscriptionEngine(settings: settings, apple: apple, cloud: cloud, hasCloudKey: { true })
        #expect(engine.beginRecording(hints: []) == nil)
        _ = try await engine.transcribe(audioURL: URL(fileURLWithPath: "/tmp/fake.wav"), hints: nil)
        #expect(apple.languages.isEmpty)
        #expect(cloud.calls == 1)
    }

    @Test func defaultUsesAppleOnNextRecordingAfterAssetsAreInstalled() async throws {
        let settings = try settings(), apple = FakeAppleSpeech(), cloud = FakeCloudSpeech()
        apple.status = .needsDownload(Locale(identifier: "en-US"))
        let engine = SelectedTranscriptionEngine(settings: settings, apple: apple, cloud: cloud, hasCloudKey: { true })
        engine.beginRecording(hints: [])?(try testBuffer())
        _ = try await engine.transcribe(audioURL: URL(fileURLWithPath: "/tmp/first.wav"), hints: nil)
        try await apple.install(language: "") { _ in }
        engine.beginRecording(hints: [])?(try testBuffer())
        #expect(try await engine.transcribe(audioURL: URL(fileURLWithPath: "/tmp/next.wav"), hints: nil) == "a live final transcript")
        #expect(cloud.calls == 1)
        #expect(settings.sttEngine == .onDevice)
    }

    @Test func failedLiveSessionRetriesCompleteRecordingOnce() async throws {
        let settings = try settings(), apple = FakeAppleSpeech(), cloud = FakeCloudSpeech()
        apple.fail = true
        let engine = SelectedTranscriptionEngine(settings: settings, apple: apple, cloud: cloud, hasCloudKey: { true })
        engine.beginRecording(hints: [])?(try testBuffer())
        #expect(try await engine.transcribe(audioURL: URL(fileURLWithPath: "/tmp/fake.wav"), hints: nil) == "cloud fallback")
        #expect(cloud.calls == 1)
    }

    @Test func cancelAndNewRecordingDoNotShareInputOrUploadCancelledAudio() async throws {
        let settings = try settings(), apple = FakeAppleSpeech(), cloud = FakeCloudSpeech()
        let engine = SelectedTranscriptionEngine(settings: settings, apple: apple, cloud: cloud, hasCloudKey: { true })
        let first = try #require(engine.beginRecording(hints: []))
        first(try testBuffer())
        await settle { apple.frames == 1600 }
        let task = Task { try await engine.transcribe(audioURL: URL(fileURLWithPath: "/tmp/fake.wav"), hints: nil) }
        task.cancel()
        _ = await task.result
        engine.cancelRecording()
        engine.beginRecording(hints: ["New"])?(try testBuffer())
        first(try testBuffer()) // A late callback from the closed stream is ignored.
        _ = try await engine.transcribe(audioURL: URL(fileURLWithPath: "/tmp/new.wav"), hints: nil)
        #expect(cloud.calls == 0)
        #expect(apple.frames == 3200)
        #expect(apple.hints == ["New"])
    }

    @Test func assetSettingsDownloadAndFailureAreVisibleAndRecoverable() async {
        let apple = FakeAppleSpeech()
        apple.status = .needsDownload(Locale(identifier: "en-US"))
        let assets = SpeechAssetSettings(provider: apple)
        await assets.refresh(language: "en")
        #expect(assets.availability == apple.status)
        apple.installFails = true
        await assets.download(language: "en")
        #expect(assets.errorMessage == "Offline")
        #expect(!assets.downloading)
        apple.installFails = false
        await assets.download(language: "en")
        #expect(assets.errorMessage == nil)
        #expect(assets.availability == .ready(Locale(identifier: "en-US")))
    }

    @Test func settingsDefaultAndExplicitCloudChoicePersist() throws {
        let name = "utter-live-persistence-\(UUID())", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        #expect(settings.sttEngine == .onDevice)
        #expect(settings.sttLanguage == "")
        settings.sttEngine = .openRouter; settings.sttLanguage = "fr"
        let restored = AppSettings(defaults: defaults)
        #expect(restored.sttEngine == .openRouter)
        #expect(restored.sttLanguage == "fr")
    }
}

struct LiveAudioTests {
    @Test func boundedInputFailsInsteadOfSilentlyDroppingSpeech() async throws {
        let audio = RecordingAudioStream(capacity: 1)
        audio.append(try testBuffer()); audio.append(try testBuffer())
        do {
            for try await _ in audio.stream {}
            Issue.record("Expected overflow failure")
        } catch { #expect(error.localizedDescription.contains("could not keep up")) }
    }

    @Test func fanOutPreservesWAVAndConversionDrainsLastFrames() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("utter-live-test-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let buffer = try testBuffer()
        let liveFrames = OSAllocatedUnfairLock(initialState: 0)
        let writer = try AudioWriter(input: buffer.format, url: url) { buffer in
            liveFrames.withLock { $0 += Int(buffer.frameLength) }
        }
        for _ in 0..<10 { writer.append(buffer) }
        try writer.finish()
        let file = try AVAudioFile(forReading: url)
        #expect(liveFrames.withLock { $0 } == Int(file.length))
        #expect(file.length == 16_000)
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let converter = try SpeechAudioConverter(input: buffer.format, output: format)
        let outputs = try converter.convert(buffer) + converter.convert(nil)
        #expect(outputs.reduce(0) { $0 + Int($1.frameLength) } == 4800)
        #expect(outputs.allSatisfy { $0.format == format })
    }
}

private struct FakeSTTCatalog: STTModelCatalog {
    func models() async throws -> [STTModel] { [STTModel(id: "test", name: "Test")] }
    func isSlow(_ model: STTModel) -> Bool { true }
}
struct STTClassificationTests {
    @Test func measuredClassificationAndCatalogCanBeReplacedWithoutNetwork() async throws {
        let catalog: any STTModelCatalog = FakeSTTCatalog()
        let model = try #require(try await catalog.models().first)
        #expect(catalog.isSlow(model))
        let measured = OpenRouterSTTModelCatalog()
        for id in OpenRouterSTTModelCatalog.recommendedIDs { #expect(!measured.isSlow(STTModel(id: id, name: id))) }
        for id in ["microsoft/mai-transcribe-2", "meta/muse-voice-transcribe-1.0", "openai/whisper-large-v3-turbo"] {
            #expect(measured.isSlow(STTModel(id: id, name: id)))
        }
    }
}
