import Foundation
import Testing
@testable import Utter

@MainActor private final class MockRecorder: AudioRecording {
    var starts = 0
    var cancelled = false
    var startError: Error?
    let url = URL(fileURLWithPath: "/tmp/utter-test.m4a")
    func start() throws { if let startError { throw startError }; starts += 1 }
    func stop() throws -> URL { url }
    func cancel() { cancelled = true }
}
@MainActor private final class MockTranscription: TranscriptionEngine {
    var error: Error?
    var hints: [String]?
    var suspended = false
    var continuation: CheckedContinuation<String, any Error>?
    func transcribe(audioURL: URL, hints: [String]?) async throws -> String {
        self.hints = hints
        if let error { throw error }
        if suspended { return try await withCheckedThrowingContinuation { continuation = $0 } }
        return "raw transcript"
    }
}
@MainActor private final class MockCleanup: CleanupEngine {
    var context: DictationContext?
    func clean(_ rawText: String, context: DictationContext) async throws -> String {
        self.context = context
        return "cleaned transcript"
    }
}
@MainActor private final class MockInserter: TextInserting {
    var texts: [String] = []
    var app: DictationContext?
    var error: Error?
    func insert(_ text: String, into app: DictationContext) async throws {
        if let error { throw error }
        texts.append(text); self.app = app
    }
}

@MainActor struct PipelineTests {
    private let app = DictationContext(bundleID: "com.apple.TextEdit", appName: "TextEdit", processID: 42)
    private func settle(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<1000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("Pipeline did not settle")
    }

    @Test func completesInOrderAndCapturesContext() async {
        let recorder = MockRecorder(), stt = MockTranscription(), cleanup = MockCleanup(), inserter = MockInserter()
        var removed: [URL] = []
        var currentApp = app
        let pipeline = DictationPipeline(recorder: recorder, transcription: stt, cleanup: cleanup, inserter: inserter,
                                         removeFile: { removed.append($0) }, frontmostApp: { currentApp })
        var states: [DictationPipeline.State] = []
        var completion: DictationCompleted?
        pipeline.onStateChange = { states.append($0) }
        pipeline.onCompleted = { completion = $0 }
        pipeline.start(hints: ["Utter"])
        pipeline.start()
        #expect(recorder.starts == 1)
        currentApp = .init(bundleID: "other.app", appName: "Other", processID: 99)
        pipeline.stop()
        pipeline.stop()
        await settle { completion != nil }
        #expect(states == [.recording, .transcribing, .cleaning, .inserting, .idle])
        #expect(stt.hints == ["Utter"])
        #expect(cleanup.context?.hints == ["Utter"])
        #expect(inserter.app?.processID == 42)
        #expect(inserter.texts == ["cleaned transcript"])
        #expect(removed == [recorder.url])
        #expect(completion?.raw == "raw transcript")
        #expect(completion?.cleaned == "cleaned transcript")
        #expect(completion?.app.processID == 42)
        #expect(pipeline.lastTranscript == "cleaned transcript")
    }

    @Test func cancellationIgnoresLateNetworkResponseAndDeletesAudio() async {
        let recorder = MockRecorder(), stt = MockTranscription(), inserter = MockInserter()
        stt.suspended = true
        var removed = false
        let pipeline = DictationPipeline(recorder: recorder, transcription: stt, cleanup: MockCleanup(), inserter: inserter,
                                         removeFile: { _ in removed = true }, frontmostApp: { app })
        pipeline.start(); pipeline.stop()
        await settle { stt.continuation != nil }
        pipeline.cancel()
        stt.continuation?.resume(returning: "late response")
        await settle { removed }
        #expect(pipeline.state == .idle)
        #expect(inserter.texts.isEmpty)
        #expect(recorder.cancelled)
    }

    @Test func failureDeletesAudioAndCanRetry() async {
        let recorder = MockRecorder(), stt = MockTranscription()
        stt.error = UtterError.message("Out of credits")
        var removed = false
        let pipeline = DictationPipeline(recorder: recorder, transcription: stt, cleanup: MockCleanup(), inserter: MockInserter(),
                                         removeFile: { _ in removed = true }, frontmostApp: { app })
        pipeline.start(); pipeline.stop()
        await settle { removed }
        #expect(pipeline.state == .error("Out of credits"))
        stt.error = nil
        pipeline.start()
        #expect(pipeline.state == .recording)
        pipeline.cancel()
    }

    @Test func maxLengthStopsAndTranscribes() async {
        let pipeline = DictationPipeline(recorder: MockRecorder(), transcription: MockTranscription(), cleanup: MockCleanup(),
                                         inserter: MockInserter(), maxDuration: .milliseconds(5), removeFile: { _ in }, frontmostApp: { app })
        var completed = false
        pipeline.onCompleted = { _ in completed = true }
        pipeline.start()
        await settle { completed }
        #expect(pipeline.state == .idle)
    }

    @Test func startFailureDoesNotEnterRecording() {
        let recorder = MockRecorder()
        recorder.startError = UtterError.message("Microphone denied")
        let pipeline = DictationPipeline(recorder: recorder, transcription: MockTranscription(), cleanup: MockCleanup(),
                                         inserter: MockInserter(), frontmostApp: { app })
        pipeline.start()
        #expect(pipeline.state == .error("Microphone denied"))
        #expect(recorder.cancelled)
    }

    @Test func missingTargetFailsBeforeRecording() {
        let recorder = MockRecorder()
        let pipeline = DictationPipeline(recorder: recorder, transcription: MockTranscription(), cleanup: MockCleanup(),
                                         inserter: MockInserter(), frontmostApp: { nil })
        pipeline.start()
        #expect(recorder.starts == 0)
        #expect(pipeline.state != .recording)
    }

    @Test func insertionFailureKeepsTranscriptForManualCopy() async {
        let inserter = MockInserter()
        inserter.error = UtterError.message("Target closed")
        let pipeline = DictationPipeline(recorder: MockRecorder(), transcription: MockTranscription(), cleanup: MockCleanup(),
                                         inserter: inserter, removeFile: { _ in }, frontmostApp: { app })
        var completed = false
        pipeline.onCompleted = { _ in completed = true }
        pipeline.start(); pipeline.stop()
        await settle { pipeline.state == .error("Target closed") }
        #expect(pipeline.lastTranscript == "cleaned transcript")
        #expect(!completed)
    }
}
