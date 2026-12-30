import AppKit
import Testing
import SwiftData
@testable import Utter

@MainActor private final class MockRecorder: AudioRecording {
    var onBuffer: AudioBufferHandler?
    var onInterruption: (() -> Void)?
    var starts = 0
    var cancelled = false
    var startError: Error?
    var stopError: Error?
    var url = URL(fileURLWithPath: "/tmp/utter-test.wav")
    func start() throws { if let startError { throw startError }; starts += 1 }
    func stop() throws -> URL { if let stopError { throw stopError }; return url }
    func cancel() { cancelled = true }
}
@MainActor private final class MockTranscription: TranscriptionEngine {
    var error: Error?
    var hints: [String]?
    var output = "raw transcript with fillers"
    var prewarms = 0
    var cancelledRecording = 0
    func prewarm() { prewarms += 1 }
    func cancelRecording() { cancelledRecording += 1 }
    var suspended = false
    var continuation: CheckedContinuation<String, any Error>?
    func transcribe(audioURL: URL, hints: [String]?) async throws -> String {
        self.hints = hints
        if let error { throw error }
        if suspended { return try await withCheckedThrowingContinuation { continuation = $0 } }
        return output
    }
}
@MainActor private final class MockCleanup: CleanupEngine {
    var context: DictationContext?
    var error: Error?
    var output = "cleaned transcript"
    var prewarms = 0
    var suspended = false
    var continuation: CheckedContinuation<String, any Error>?
    func prewarm() { prewarms += 1 }
    func clean(_ rawText: String, context: DictationContext) async throws -> String {
        self.context = context
        if let error { throw error }
        if suspended { return try await withCheckedThrowingContinuation { continuation = $0 } }
        return output
    }
}
@MainActor private final class MockInserter: TextInserting {
    var texts: [String] = []
    var app: DictationContext?
    var error: Error?
    var prePasteOperation: ((String) async throws -> Void)?
    var postPasteOperation: ((String) async -> Void)?
    var operation: ((String) async throws -> Void)?
    var afterPaste: (() -> Void)?
    func insert(_ text: String, into app: DictationContext, onPaste: () -> Void) async throws {
        if let error { throw error }
        try await prePasteOperation?(text)
        try await operation?(text)
        texts.append(text); self.app = app
        onPaste()
        afterPaste?()
        await postPasteOperation?(text)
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
        #expect(stt.prewarms == 1)
        #expect(cleanup.prewarms == 1)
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
        #expect(completion?.raw == "raw transcript with fillers")
        #expect(completion?.cleaned == "cleaned transcript")
        #expect(completion?.app.processID == 42)
        #expect(pipeline.lastTranscript == "cleaned transcript")
    }

    @Test func postprocessRunsAfterCleanupAndPersistsCompletion() async throws {
        let container = try ModelContainer(for: DictionaryEntry.self, DictationRecord.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let name = "utter-completion-test-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = HistorySettings(defaults: defaults)
        settings.retention = .forever
        let store = PersonalDataStore(container: container, settings: settings)
        try store.addEntry(term: "cleaned", replacement: "Final")
        let stt = MockTranscription(), cleanup = MockCleanup(), inserter = MockInserter()
        let pipeline = DictationPipeline(recorder: MockRecorder(), transcription: stt, cleanup: cleanup,
                                         inserter: inserter, removeFile: { _ in },
                                         postprocess: { store.replace($0) }, frontmostApp: { app })
        pipeline.onCompleted = { completed in
            do { try store.record(completed) } catch { Issue.record("History save failed: \(error)") }
        }
        pipeline.start(hints: store.hints); pipeline.stop()
        await settle { !store.records.isEmpty }
        #expect(stt.hints == ["Final"])
        #expect(cleanup.context?.hints == ["Final"])
        #expect(inserter.texts == ["Final transcript"])
        #expect(pipeline.lastTranscript == "Final transcript")
        let reloaded = PersonalDataStore(container: container, settings: settings)
        #expect(reloaded.records.first?.cleanedText == "Final transcript")
        #expect(reloaded.records.first?.rawText == "raw transcript with fillers")
    }

    @Test(arguments: ["failure", "timeout", "empty", "missingKey"])
    func cleanupFailureAppliesPostprocessAndNotifies(kind: String) async {
        let cleanup = MockCleanup(), inserter = MockInserter()
        switch kind {
        case "empty": cleanup.output = "  \n"
        case "timeout": cleanup.error = URLError(.timedOut)
        case "missingKey": cleanup.error = MissingCleanupKeyError()
        default: cleanup.error = UtterError.message("Unavailable")
        }
        var notice: String?
        var completion: DictationCompleted?
        var postprocessed = false
        let pipeline = DictationPipeline(
            recorder: MockRecorder(),
            transcription: MockTranscription(),
            cleanup: cleanup,
            inserter: inserter,
            removeFile: { _ in },
            postprocess: { raw in
                postprocessed = true
                return raw.replacingOccurrences(of: "fillers", with: "Utter")
            },
            frontmostApp: { app }
        )
        pipeline.onCleanupFallback = { notice = $0 }
        pipeline.onCompleted = { completion = $0 }
        pipeline.start(); pipeline.stop()
        await settle { completion != nil }
        #expect(postprocessed)
        #expect(inserter.texts == ["raw transcript with Utter"])
        #expect(pipeline.lastTranscript == "raw transcript with Utter")
        #expect(completion?.raw == "raw transcript with fillers")
        #expect(completion?.cleaned == "raw transcript with Utter")
        let expectedStatus: CleanupStatus = switch kind {
        case "timeout": .timedOut
        case "missingKey": .missingKey
        default: .failed
        }
        #expect(completion?.cleanupStatus == expectedStatus)
        #expect(notice == expectedStatus.fallbackNotice)
        #expect(pipeline.state == .idle)
    }

    @Test func cleanupFallbackRetainsRawWhenPostprocessProducesWhitespace() async {
        let cleanup = MockCleanup(), inserter = MockInserter()
        cleanup.error = MissingCleanupKeyError()
        var completion: DictationCompleted?
        let pipeline = DictationPipeline(
            recorder: MockRecorder(),
            transcription: MockTranscription(),
            cleanup: cleanup,
            inserter: inserter,
            removeFile: { _ in },
            postprocess: { _ in "   " },
            frontmostApp: { app }
        )
        pipeline.onCompleted = { completion = $0 }
        pipeline.start(); pipeline.stop()
        await settle { completion != nil }
        #expect(inserter.texts == ["raw transcript with fillers"])
        #expect(completion?.cleaned == "raw transcript with fillers")
    }

    @Test(arguments: ["hello", "hello world", "  hello\nworld again  ", "four words need cleanup"])
    func shortTranscriptsSkipCleanup(text: String) async {
        let stt = MockTranscription(), cleanup = MockCleanup(), inserter = MockInserter()
        stt.output = text
        var completion: DictationCompleted?
        let pipeline = DictationPipeline(recorder: MockRecorder(), transcription: stt, cleanup: cleanup,
                                         inserter: inserter, removeFile: { _ in },
                                         postprocess: { $0.replacingOccurrences(of: "hello", with: "Hello") }, frontmostApp: { app })
        pipeline.onCompleted = { completion = $0 }
        pipeline.start(); pipeline.stop()
        await settle { completion != nil }
        let short = text.split(whereSeparator: { $0.isWhitespace }).count <= 3
        #expect((cleanup.context == nil) == short)
        #expect(completion?.cleanupStatus == (short ? .shortTranscript : .ok))
        #expect(inserter.texts == [short ? text.replacingOccurrences(of: "hello", with: "Hello") : "cleaned transcript"])
        if short { #expect(completion?.latency?.cleanup == 0) }
    }

    @Test(arguments: [
        ("అందరికీ అది చాలా ఈక్వల్లీ ఇంపార్టెంట్", false),
        ("చాలా బాగుంది", false),
        ("నమస్తే", false),
        ("andariki adi chala equally important", false),
        ("ela unnaru", false),
        ("muchas gracias", false),
        ("今天下午三点开会", false),
        ("えーと明日の予定を確認します", false),
        ("음 내일 회의합시다", false),
        ("พรุ่งนี้เจอกันนะครับ", false),
        ("你好", false),
        ("はい", false)
    ])
    func nonEnglishTranscriptsNeverSkipCleanupEvenWhenShort(text: String, expectedShort: Bool) async {
        let stt = MockTranscription(), cleanup = MockCleanup(), inserter = MockInserter()
        stt.output = text
        cleanup.output = "It is equally important for everyone."
        var completion: DictationCompleted?
        let pipeline = DictationPipeline(
            recorder: MockRecorder(),
            transcription: stt,
            cleanup: cleanup,
            inserter: inserter,
            removeFile: { _ in },
            frontmostApp: { app }
        )
        pipeline.onCompleted = { completion = $0 }
        pipeline.start(); pipeline.stop()
        await settle { completion != nil }
        #expect((cleanup.context == nil) == expectedShort)
        #expect(completion?.cleanupStatus == (expectedShort ? .shortTranscript : .ok))
        #expect(inserter.texts == ["It is equally important for everyone."])
    }

    @Test func teluguTranscriptTranslatesToEnglishEvenWhenCleanupIsDisabled() async {
        let stt = MockTranscription(), cleanup = MockCleanup(), inserter = MockInserter()
        stt.output = "అందరికీ అది చాలా ఈక్వల్లీ ఇంపార్టెంట్"
        cleanup.output = "It is equally important for everyone."
        var completion: DictationCompleted?
        let pipeline = DictationPipeline(
            recorder: MockRecorder(),
            transcription: stt,
            cleanup: cleanup,
            inserter: inserter,
            removeFile: { _ in },
            cleanupEnabled: { false },
            frontmostApp: { app }
        )
        pipeline.onCompleted = { completion = $0 }
        pipeline.start(); pipeline.stop()
        await settle { completion != nil }
        #expect(cleanup.context != nil)
        #expect(completion?.cleanupStatus == .ok)
        #expect(inserter.texts == ["It is equally important for everyone."])
    }

    @Test func codeToneRunsCleanupEvenForShortCommands() async {
        let stt = MockTranscription(), cleanup = MockCleanup(), inserter = MockInserter()
        stt.output = "Git status."
        cleanup.output = "git status"
        var completion: DictationCompleted?
        let terminalApp = DictationContext(bundleID: "com.apple.Terminal", appName: "Terminal", processID: 77)
        let pipeline = DictationPipeline(
            recorder: MockRecorder(),
            transcription: stt,
            cleanup: cleanup,
            inserter: inserter,
            removeFile: { _ in },
            tonePreset: { TonePreset.resolve(bundleID: $0.bundleID, overrides: ["custom.ide": .code]) },
            frontmostApp: { terminalApp }
        )
        pipeline.onCompleted = { completion = $0 }
        pipeline.start(); pipeline.stop()
        await settle { completion != nil }
        #expect(cleanup.context != nil)
        #expect(completion?.cleanupStatus == .ok)
        #expect(inserter.texts == ["git status"])
    }

    @Test func postPasteCancelPreservesCompletionAndNotices() async {
        let cleanup = MockCleanup(), inserter = MockInserter()
        cleanup.error = CleanupTimeoutError()
        var restoreContinuation: CheckedContinuation<Void, Never>?
        var didPaste = false
        inserter.afterPaste = { didPaste = true }
        inserter.postPasteOperation = { _ in
            await withCheckedContinuation { restoreContinuation = $0 }
        }
        var completion: DictationCompleted?
        var fallbackNotice: String?
        let pipeline = DictationPipeline(
            recorder: MockRecorder(),
            transcription: MockTranscription(),
            cleanup: cleanup,
            inserter: inserter,
            removeFile: { _ in },
            frontmostApp: { app }
        )
        pipeline.onCompleted = { completion = $0 }
        pipeline.onCleanupFallback = { fallbackNotice = $0 }
        pipeline.start(); pipeline.stop()
        await settle { didPaste && restoreContinuation != nil }
        #expect(!pipeline.hasCancelableWork)
        // Simulate pressing Esc right after paste during the 350ms clipboard restore delay.
        pipeline.cancel()
        restoreContinuation?.resume()
        await settle { completion != nil }
        #expect(completion?.cleaned == "raw transcript with fillers")
        #expect(fallbackNotice == CleanupStatus.timedOut.fallbackNotice)
        #expect(pipeline.state == .idle)
    }

    @Test func prePasteCancelAbortsBeforePasteAndDropsCompletion() async {
        let inserter = MockInserter()
        var prePasteContinuation: CheckedContinuation<Void, any Error>?
        inserter.prePasteOperation = { _ in
            try await withCheckedThrowingContinuation { prePasteContinuation = $0 }
        }
        var completion: DictationCompleted?
        let pipeline = DictationPipeline(
            recorder: MockRecorder(),
            transcription: MockTranscription(),
            cleanup: MockCleanup(),
            inserter: inserter,
            removeFile: { _ in },
            frontmostApp: { app }
        )
        pipeline.onCompleted = { completion = $0 }
        pipeline.start(); pipeline.stop()
        await settle { prePasteContinuation != nil }
        #expect(pipeline.hasCancelableWork)
        pipeline.cancel()
        prePasteContinuation?.resume(throwing: CancellationError())
        try? await Task.sleep(for: .milliseconds(10))
        #expect(inserter.texts.isEmpty)
        #expect(completion == nil)
    }

    @Test func cancelWhileIdleOrErrorDoesNotReemitIdleStateChange() {
        let recorder = MockRecorder()
        recorder.startError = UtterError.message("Mic missing")
        let pipeline = DictationPipeline(
            recorder: recorder,
            transcription: MockTranscription(),
            cleanup: MockCleanup(),
            inserter: MockInserter(),
            frontmostApp: { app }
        )
        var changes: [DictationPipeline.State] = []
        pipeline.onStateChange = { changes.append($0) }
        pipeline.cancel()
        #expect(changes.isEmpty)
        pipeline.start()
        #expect(changes == [.error("Mic missing")])
        pipeline.cancel()
        #expect(changes == [.error("Mic missing")])
    }

    @Test func removeFileStillRunsIfPipelineDeallocatesDuringTask() async {
        let stt = MockTranscription()
        stt.suspended = true
        let expectedURL = URL(fileURLWithPath: "/tmp/utter-dealloc-\(UUID()).wav")
        var removedURLs: [URL] = []
        do {
            let recorder = MockRecorder()
            recorder.url = expectedURL
            let pipeline = DictationPipeline(
                recorder: recorder,
                transcription: stt,
                cleanup: MockCleanup(),
                inserter: MockInserter(),
                removeFile: { removedURLs.append($0) },
                frontmostApp: { app }
            )
            pipeline.start()
            pipeline.stop()
            await settle { stt.continuation != nil }
        }
        stt.continuation?.resume(returning: "hello")
        await settle { removedURLs == [expectedURL] }
        #expect(removedURLs == [expectedURL])
    }

    @Test(arguments: [false, true]) func timingUsesInjectedMonotonicClock(timeout: Bool) async {
        var ticks: [TimeInterval] = [10, 11, 11.1, 12, 12.2]
        let cleanup = MockCleanup(), inserter = MockInserter()
        if timeout { cleanup.error = CleanupTimeoutError() }
        // The inserter is still busy restoring the clipboard after the paste callback.
        inserter.afterPaste = { ticks.append(99) }
        var completion: DictationCompleted?
        let pipeline = DictationPipeline(recorder: MockRecorder(), transcription: MockTranscription(), cleanup: cleanup,
                                         inserter: inserter, removeFile: { _ in },
                                         now: { ticks.removeFirst() }, frontmostApp: { app })
        pipeline.onCompleted = { completion = $0 }
        pipeline.start(); pipeline.stop()
        await settle { completion != nil }
        #expect(ticks == [99])
        #expect(completion?.cleanupStatus == (timeout ? .timedOut : .ok))
        #expect(completion?.latency?.stt == 1)
        #expect(abs((completion?.latency?.cleanup ?? 0) - 0.9) < 0.001)
        #expect(abs((completion?.latency?.total ?? 0) - 2.2) < 0.001)
    }

    @Test func disabledCleanupHasSeparateStatus() async {
        let cleanup = MockCleanup()
        var completion: DictationCompleted?
        let pipeline = DictationPipeline(recorder: MockRecorder(), transcription: MockTranscription(), cleanup: cleanup,
                                         inserter: MockInserter(), removeFile: { _ in }, cleanupEnabled: { false }, frontmostApp: { app })
        pipeline.onCompleted = { completion = $0 }
        pipeline.start(); pipeline.stop()
        await settle { completion != nil }
        #expect(cleanup.prewarms == 0)
        #expect(cleanup.context == nil)
        #expect(completion?.cleanupStatus == .disabled)
        #expect(completion?.latency?.cleanup == 0)
    }

    @Test func shortDictationDoesNotConsumeMissingKeyNotice() async throws {
        struct EmptyKeyStorage: APIKeyStorage {
            func read() throws -> String { "" }
            func save(_ key: String) throws {}
        }
        let name = "utter-no-key-pipeline-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = CleanupSettings(defaults: defaults)
        settings.engine = .openRouter
        let cleanup = SelectedCleanupEngine(settings: settings, apiKeyStore: APIKeyStore(storage: EmptyKeyStorage()))
        let inserter = MockInserter(), stt = MockTranscription()
        let pipeline = DictationPipeline(recorder: MockRecorder(), transcription: stt, cleanup: cleanup,
            inserter: inserter, removeFile: { _ in }, frontmostApp: { app })
        var completions: [DictationCompleted] = []
        var notices: [String] = []
        pipeline.onCompleted = { completion in
            completions.append(completion)
            if let notice = settings.takeMissingKeyNotice(for: completion.cleanupStatus) { notices.append(notice) }
        }
        stt.output = "hello there"
        pipeline.start(); pipeline.stop()
        await settle { completions.count == 1 }
        #expect(notices.isEmpty)
        #expect(!defaults.bool(forKey: "hasShownMissingCleanupKeyNotice"))
        stt.output = "raw transcript with fillers"
        for count in 2...3 {
            pipeline.start(); pipeline.stop()
            await settle { completions.count == count }
            #expect(notices == ["Add an OpenRouter key in Settings for AI cleanup"])
        }
        #expect(inserter.texts == ["hello there", "raw transcript with fillers", "raw transcript with fillers"])
        #expect(completions.map(\.cleanupStatus) == [.shortTranscript, .missingKey, .missingKey])
        #expect(notices == ["Add an OpenRouter key in Settings for AI cleanup"])
        #expect(pipeline.state == .idle)
    }

    @Test func postPasteMissingKeyCompletionDuringNextRecordingDefersNoticeUntilIdle() async throws {
        struct EmptyKeyStorage: APIKeyStorage {
            func read() throws -> String { "" }
            func save(_ key: String) throws {}
        }
        let name = "utter-deferred-key-notice-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = CleanupSettings(defaults: defaults)
        settings.engine = .openRouter
        let cleanup = SelectedCleanupEngine(settings: settings, apiKeyStore: APIKeyStore(storage: EmptyKeyStorage()))
        let inserter = MockInserter(), stt = MockTranscription()
        let overlay = RecordingOverlay()
        var firstRestoreContinuation: CheckedContinuation<Void, Never>?
        var didPasteFirst = false
        inserter.afterPaste = {
            if !didPasteFirst { didPasteFirst = true }
        }
        inserter.postPasteOperation = { _ in
            if firstRestoreContinuation == nil {
                await withCheckedContinuation { firstRestoreContinuation = $0 }
            }
        }
        let pipeline = DictationPipeline(
            recorder: MockRecorder(),
            transcription: stt,
            cleanup: cleanup,
            inserter: inserter,
            removeFile: { _ in },
            frontmostApp: { app }
        )
        var completions = 0
        pipeline.onStateChange = { overlay.show($0) }
        pipeline.onCompleted = { completed in
            completions += 1
            if pipeline.state == .idle, let notice = settings.takeMissingKeyNotice(for: completed.cleanupStatus) {
                overlay.showNotice(notice, duration: .seconds(6))
            }
        }

        // Dictation #1 pastes with .missingKey, then pauses during 350ms restore.
        pipeline.start(); pipeline.stop()
        await settle { didPasteFirst && firstRestoreContinuation != nil }

        // User cancels post-paste and immediately starts Dictation #2 (.recording).
        pipeline.cancel()
        pipeline.start()
        #expect(pipeline.state == .recording)
        #expect(overlay.model.state == .recording)

        // Dictation #1 finishes its 350ms restore while Dictation #2 is .recording:
        // must NOT clobber .recording overlay or consume the one-time notice flag.
        firstRestoreContinuation?.resume()
        await settle { completions == 1 }
        #expect(overlay.model.state == .recording)
        #expect(overlay.model.notice == nil)
        #expect(!defaults.bool(forKey: "hasShownMissingCleanupKeyNotice"))

        // Dictation #2 finishes in .idle and displays the deferred one-time missing-key notice.
        inserter.postPasteOperation = nil
        pipeline.stop()
        await settle { completions == 2 }
        #expect(pipeline.state == .idle)
        #expect(overlay.model.notice == "Add an OpenRouter key in Settings for AI cleanup")
        #expect(defaults.bool(forKey: "hasShownMissingCleanupKeyNotice"))
    }

    @Test func cancellationDuringCleanupNeverPastesRawOrNotifies() async {
        let cleanup = MockCleanup(), inserter = MockInserter()
        cleanup.suspended = true
        var removed = false
        var notified = false
        let pipeline = DictationPipeline(recorder: MockRecorder(), transcription: MockTranscription(), cleanup: cleanup,
                                         inserter: inserter, removeFile: { _ in removed = true }, frontmostApp: { app })
        pipeline.onCleanupFallback = { _ in notified = true }
        pipeline.start(); pipeline.stop()
        await settle { cleanup.continuation != nil }
        pipeline.cancel()
        cleanup.continuation?.resume(throwing: URLError(.cancelled))
        await settle { removed }
        #expect(inserter.texts.isEmpty)
        #expect(!notified)
        #expect(pipeline.state == .idle)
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

    @Test(arguments: [false, true]) func shutdownWaitsForTranscriptionCleanup(afterPriorCancel: Bool) async throws {
        let recorder = MockRecorder(), stt = MockTranscription(), inserter = MockInserter()
        recorder.url = FileManager.default.temporaryDirectory.appendingPathComponent("utter-shutdown-\(UUID()).wav")
        try Data([1, 2, 3]).write(to: recorder.url)
        defer { try? FileManager.default.removeItem(at: recorder.url) }
        stt.suspended = true
        let pipeline = DictationPipeline(recorder: recorder, transcription: stt, cleanup: MockCleanup(), inserter: inserter,
                                         frontmostApp: { app })
        pipeline.start(); pipeline.stop()
        await settle { stt.continuation != nil }
        if afterPriorCancel {
            pipeline.cancel()
            pipeline.start()
        }
        var shutdownFinished = false
        let shutdown = Task { await pipeline.shutdown(); shutdownFinished = true }
        await settle { recorder.cancelled && pipeline.state == .idle }
        #expect(!shutdownFinished)
        #expect(FileManager.default.fileExists(atPath: recorder.url.path))
        let starts = recorder.starts
        pipeline.start()
        #expect(recorder.starts == starts)
        stt.continuation?.resume(returning: "late response")
        await shutdown.value
        #expect(shutdownFinished)
        #expect(!FileManager.default.fileExists(atPath: recorder.url.path))
        #expect(inserter.texts.isEmpty)
        #expect(pipeline.state == .idle)
    }

    @Test(arguments: [false, true]) func shutdownWaitsForClipboardRestoration(newCopy: Bool) async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let first = NSPasteboardItem()
        first.setString("original", forType: .string)
        first.setData(Data([1, 2, 3]), forType: .init("com.utter.test.binary"))
        let second = NSPasteboardItem()
        second.setString("second", forType: .string)
        pasteboard.writeObjects([first, second])
        let snapshot = try PasteboardSnapshot(pasteboard: pasteboard)
        let textInserter = TextInserter(pasteboard: pasteboard)
        let inserter = MockInserter()
        var postedPaste = false
        inserter.operation = { text in
            try await textInserter.pasteAndRestore(text) { postedPaste = true }
        }
        var removedAudio = false
        var completed = false
        let pipeline = DictationPipeline(recorder: MockRecorder(), transcription: MockTranscription(), cleanup: MockCleanup(),
                                         inserter: inserter, removeFile: { _ in removedAudio = true }, frontmostApp: { app })
        pipeline.onCompleted = { _ in completed = true }
        pipeline.start(); pipeline.stop()
        await settle { postedPaste }
        #expect(pasteboard.string(forType: .string) == "cleaned transcript")
        var shutdownFinished = false
        let shutdown = Task { await pipeline.shutdown(); shutdownFinished = true }
        await settle { pipeline.state == .idle }
        #expect(!shutdownFinished)
        #expect(!removedAudio)
        if newCopy {
            pasteboard.clearContents()
            pasteboard.setString("new user copy", forType: .string)
        }
        await shutdown.value
        #expect(shutdownFinished)
        #expect(removedAudio)
        #expect(!completed)
        if newCopy {
            #expect(pasteboard.string(forType: .string) == "new user copy")
        } else {
            #expect(try PasteboardSnapshot(pasteboard: pasteboard) == snapshot)
        }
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

    @Test func stopErrorTransitionsOutOfRecordingAndCancelsTranscriptionStream() {
        let recorder = MockRecorder(), stt = MockTranscription()
        recorder.stopError = UtterError.message("Audio file could not be finalized")
        let pipeline = DictationPipeline(
            recorder: recorder,
            transcription: stt,
            cleanup: MockCleanup(),
            inserter: MockInserter(),
            frontmostApp: { app }
        )
        pipeline.start()
        pipeline.stop()
        #expect(pipeline.state == .error("Audio file could not be finalized"))
        #expect(stt.cancelledRecording == 1)
    }

    @Test func recorderInterruptionStopsActiveRecording() async {
        let pipeline = DictationPipeline(
            recorder: MockRecorder(),
            transcription: MockTranscription(),
            cleanup: MockCleanup(),
            inserter: MockInserter(),
            removeFile: { _ in },
            frontmostApp: { app }
        )
        var completed = false
        pipeline.onCompleted = { _ in completed = true }
        pipeline.start()
        #expect(pipeline.state == .recording)
        pipeline.handleRecorderInterruption()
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
