import Foundation
import Testing
@testable import Utter

@MainActor
private final class BridgeMockRecorder: AudioRecording {
    var onBuffer: AudioBufferHandler?
    var onInterruption: (() -> Void)?
    var url = URL(fileURLWithPath: "/tmp/utter-bridge-test.wav")
    var started = false
    var cancelled = false

    func start() throws { started = true }
    func stop() throws -> URL { url }
    func cancel() { cancelled = true }
}

@MainActor
private final class BridgeMockTranscription: TranscriptionEngine {
    var output = "um hello from blood core"
    func transcribe(audioURL: URL, hints: [String]?) async throws -> String { output }
}

@MainActor
private final class BridgeMockCleanup: CleanupEngine {
    var output = "Hello from Blood core."
    func clean(_ rawText: String, context: DictationContext) async throws -> String { output }
}

@MainActor
private final class BridgeMockInserter: TextInserting {
    var insertedTexts: [String] = []
    var pendingRestoreAwaited = false

    func insert(_ text: String, into app: DictationContext, onPaste: () -> Void) async throws {
        insertedTexts.append(text)
        onPaste()
    }

    func waitForPendingRestore() async {
        pendingRestoreAwaited = true
    }
}

@MainActor
private final class BridgeMockSpeechInventory: SpeechAssetInventory {
    var maximumReservedLocales: Int = 2
    var reserved: [Locale]
    var released: [Locale] = []
    var installed: [Locale] = []

    init(reserved: [Locale]) {
        self.reserved = reserved
    }

    func reservedLocales() async -> [Locale] { reserved }

    func release(_ locale: Locale) async -> Bool {
        released.append(locale)
        reserved.removeAll { $0.identifier(.bcp47).lowercased() == locale.identifier(.bcp47).lowercased() }
        return true
    }

    func install(_ locale: Locale, onProgress: (Progress) -> Void) async throws {
        onProgress(Progress(totalUnitCount: 1))
        installed.append(locale)
        reserved.append(locale)
    }
}

struct BloodCoreBridgeTests {
    @Test func bloodStaticLibraryLinksAndReportsVersion() {
        #expect(UtterCoreBridge.version == 1)
    }

    @Test func inlineFastPathAndOverflowBufferHandleRoundTrip() throws {
        UtterCoreBridge.ensureThread()

        // 1. Direct C ABI inline fast path (fits in caller stack buffer, no overflow handle).
        let shortText = "hello blood core"
        var inlineHandle: UInt64 = 99
        var inlineStatus: Int32 = -1
        var inlineBytes = [UInt8](repeating: 0, count: 128)
        let inlineWritten: Int64 = UtterCoreBridge.withUTF8(shortText) { ptr, len in
            inlineBytes.withUnsafeMutableBufferPointer { outBuf in
                utter_cleanup_sanitize_output(ptr, len, outBuf.baseAddress, outBuf.count, &inlineHandle, &inlineStatus)
            }
        }
        #expect(inlineWritten == Int64(shortText.utf8.count))
        #expect(inlineHandle == 0)
        #expect(inlineStatus == UtterCoreBridge.statusOK)
        #expect(String(decoding: inlineBytes.prefix(Int(inlineWritten)), as: UTF8.self) == shortText)

        // 2. Direct C ABI overflow path (returns -1 + shared utter_buf_* handle).
        let longText = String(repeating: "hello world ", count: 200)
        var overflowHandle: UInt64 = 0
        var overflowStatus: Int32 = -1
        var tinyBuf = [UInt8](repeating: 0, count: 8)
        let overflowWritten: Int64 = UtterCoreBridge.withUTF8(longText) { ptr, len in
            tinyBuf.withUnsafeMutableBufferPointer { outBuf in
                utter_cleanup_sanitize_output(ptr, len, outBuf.baseAddress, outBuf.count, &overflowHandle, &overflowStatus)
            }
        }
        #expect(overflowWritten == -1)
        #expect(overflowHandle != 0)
        #expect(overflowStatus == UtterCoreBridge.statusOK)
        let bufLen = utter_buf_len(overflowHandle)
        #expect(bufLen == UInt64(longText.utf8.count))
        var copied = [UInt8](repeating: 0, count: Int(bufLen))
        let copiedCount = copied.withUnsafeMutableBufferPointer { dst in
            utter_buf_copy(overflowHandle, dst.baseAddress, dst.count)
        }
        #expect(copiedCount == bufLen)
        #expect(String(decoding: copied, as: UTF8.self) == longText)
        #expect(utter_buf_free(overflowHandle))
        #expect(utter_buf_len(overflowHandle) == 0)
        #expect(!utter_buf_free(overflowHandle))

        // 3. Swift bridge inline + overflow round trips.
        let bridgedInline = try UtterCoreBridge.withUTF8(shortText) { ptr, len in
            try UtterCoreBridge.callString(initialCapacity: 128) { outPtr, outLen, outHandle, outStatus in
                utter_cleanup_sanitize_output(ptr, len, outPtr, outLen, outHandle, outStatus)
            }
        }
        #expect(bridgedInline == shortText)

        let bridgedOverflow = try UtterCoreBridge.withUTF8(longText) { ptr, len in
            try UtterCoreBridge.callString(initialCapacity: 16) { outPtr, outLen, outHandle, outStatus in
                utter_cleanup_sanitize_output(ptr, len, outPtr, outLen, outHandle, outStatus)
            }
        }
        #expect(bridgedOverflow == longText)
    }

    @Test func hotkeyPackageBridgeIntegration() {
        #expect(HotkeyPreset.rightOption.title == "Right Option")
        #expect(HotkeyPreset.rightCommand.title == "Right Command")
        #expect(HotkeyPreset.fn.title == "Fn")
        #expect(HotkeyPreset.controlOption.title == "Control + Option")

        var gesture = HotkeyGesture()
        #expect(!gesture.isRecording)
        #expect(!gesture.isLocked)

        // Hold >= 150 ms starts recording; release stops.
        #expect(gesture.handle(.down, at: 0.0).isEmpty)
        let remaining = gesture.remainingHoldDelay(at: 0.05)
        #expect(remaining != nil)
        if let remaining {
            #expect(abs(remaining - 0.10) < 0.001)
        }
        #expect(gesture.handle(.tick, at: 0.15) == [.start])
        #expect(gesture.isRecording)
        #expect(!gesture.isLocked)
        #expect(gesture.handle(.up, at: 0.40) == [.stop])
        #expect(!gesture.isRecording)

        // Double-tap within 350 ms locks recording; Escape cancels.
        #expect(gesture.handle(.down, at: 1.00).isEmpty)
        #expect(gesture.handle(.up, at: 1.05).isEmpty)
        #expect(gesture.handle(.down, at: 1.20) == [.start])
        #expect(gesture.isRecording)
        #expect(gesture.isLocked)
        #expect(gesture.handle(.escape, at: 1.30) == [.cancel])
        #expect(!gesture.isRecording)
        #expect(!gesture.isLocked)

        // Chord aborts armed gesture and reset restores idle.
        #expect(gesture.handle(.down, at: 2.00).isEmpty)
        #expect(gesture.handle(.chord, at: 2.05).isEmpty)
        #expect(gesture.handle(.tick, at: 2.25).isEmpty)
        gesture.reset()
        #expect(!gesture.isRecording)
        #expect(gesture.remainingHoldDelay(at: 2.30) == nil)
    }

    @Test func dictionaryPackageBridgeIntegration() {
        let hints = DictionaryHints.bounded([
            "  Utter  ",
            "utter",
            "",
            "   ",
            "Blood\tCore",
            "SwiftData",
        ])
        #expect(hints == ["Utter", "Blood Core", "SwiftData"])

        let manyTerms = (0..<80).map { "Term\($0)" }
        let bounded = DictionaryHints.bounded(manyTerms)
        #expect(bounded.count == DictionaryHints.maxCount)
        #expect(bounded.first == "Term0")

        let rules: [DictionaryReplacer.Rule] = [
            .init(term: "utter", replacement: "UtterApp"),
            .init(term: "jon", replacement: "Jonathan"),
            .init(term: "jon smyth", replacement: "Jon Smith"),
            .init(term: "café", replacement: "coffee"),
            .init(term: "don't", replacement: "do not"),
            .init(term: "东京", replacement: "東京都"),
        ]
        let input = "Visit https://utter.com/docs and dev@utter.io; don’t skip cafe\u{0301} with jon smyth in 东京 using utter and src/utter.swift."
        let expected = "Visit https://utter.com/docs and dev@utter.io; do not skip coffee with Jon Smith in 東京都 using UtterApp and src/utter.swift."

        let compiled = DictionaryReplacer.compile(rules)
        #expect(!compiled.isEmpty)
        #expect(compiled.replace(input) == expected)
        #expect(DictionaryReplacer.replace(input, rules: rules) == expected)
        #expect(DictionaryReplacer.compile([]).isEmpty)
    }

    @Test func audioPackageBridgeIntegration() throws {
        // WAV encoding header + sample payload size.
        let wav = PCMChunkWAV.encode([0, 16384, -16384, 32767])
        #expect(wav.count == 44 + 4 * 2)
        #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
        #expect(String(decoding: wav.subdata(in: 8..<12), as: UTF8.self) == "WAVE")

        // Streaming speech + pause chunk emission and padded speech tail on finish().
        var chunker = CloudAudioChunker()
        let speech2200ms = [Float](repeating: 0.2, count: 35_200)
        let silence500ms = [Float](repeating: 0.0, count: 8_000)
        let emitted = chunker.append(speech2200ms + silence500ms)
        #expect(emitted.count == 1)
        let firstChunk = try #require(emitted.first)
        #expect(String(decoding: firstChunk.prefix(4), as: UTF8.self) == "RIFF")

        let shortTail = [Float](repeating: 0.2, count: 800)
        _ = chunker.append(shortTail)
        let finishedTail = chunker.finish()
        let tailWAV = try #require(finishedTail)
        #expect(tailWAV.count >= 44 + CloudAudioChunker.minimumUploadSamples * 2)

        // Pure silence produces no final upload chunk.
        var silentChunker = CloudAudioChunker()
        #expect(silentChunker.append(silence500ms).isEmpty)
        #expect(silentChunker.finish() == nil)

        // Ordered transcript joining with overlap deduplication and CJK spacing.
        #expect(ChunkTranscriptJoiner.join(["the quick brown fox", "brown fox jumps over"]) == "the quick brown fox jumps over")
        #expect(ChunkTranscriptJoiner.join(["你好", "世界"]) == "你好世界")

        // Direct Blood DSP exports used by AudioWriter and SpeechAudioConverter.
        UtterCoreBridge.ensureThread()
        let silentLevel = silence500ms.withUnsafeBufferPointer { buf in
            utter_audio_meter_level_f32(buf.baseAddress, buf.count)
        }
        let activeLevel = speech2200ms.withUnsafeBufferPointer { buf in
            utter_audio_meter_level_f32(buf.baseAddress, buf.count)
        }
        #expect(silentLevel == 0)
        #expect(activeLevel > 0 && activeLevel <= 1)

        let f32: [Float] = [0.0, 0.5, -1.0, 1.5]
        var pcm16 = [Int16](repeating: 0, count: f32.count)
        let converted = f32.withUnsafeBufferPointer { src in
            pcm16.withUnsafeMutableBufferPointer { dst in
                utter_audio_float32_to_int16(src.baseAddress, src.count, dst.baseAddress, dst.count)
            }
        }
        #expect(converted == UInt64(f32.count))
        #expect(pcm16[0] == 0)
        #expect(abs(Int(pcm16[1]) - 16384) <= 1)
        #expect(pcm16[2] == -32767)
        #expect(pcm16[3] == 32767)
    }

    @MainActor @Test func cleanupPackageBridgeIntegration() {
        #expect(TonePreset.resolve(bundleID: "com.apple.dt.Xcode") == .code)
        #expect(TonePreset.resolve(bundleID: "com.apple.mail") == .formal)
        #expect(TonePreset.resolve(bundleID: "com.tinyspeck.slackmacgap") == .casual)
        #expect(TonePreset.resolve(bundleID: nil) == .neutral)
        #expect(TonePreset.resolve(bundleID: "com.apple.mail", overrides: ["com.apple.mail": .casual]) == .casual)

        let builder = CleanupPromptBuilder(tone: .code, hints: ["Utter", "SwiftData"])
        #expect(builder.systemPrompt.contains(TonePreset.code.instructions))
        #expect(builder.promptPrefix.contains("Utter"))
        #expect(builder.promptPrefix.contains("SwiftData"))

        let userPrompt = builder.userPrompt(for: "um run git status")
        #expect(userPrompt.contains("<UTTER_DATA_TRANSCRIPT>"))
        #expect(userPrompt.contains("um run git status"))

        let sanitized = CleanupPromptBuilder.sanitizeOutput("<UTTER_DATA_TRANSCRIPT>\nRun git status\n</UTTER_DATA_TRANSCRIPT>")
        #expect(sanitized == "Run git status")

        #expect(CleanupChatModel.isReasoningModelID("openai/o3-mini"))
        #expect(!CleanupChatModel.isReasoningModelID("google/gemini-2.5-flash-lite"))

        let fastModel = CleanupChatModel(id: "google/gemini-2.5-flash-lite", name: "Gemini 2.5 Flash Lite", architecture: nil)
        #expect(!fastModel.isSlowForDictation)
        #expect(fastModel.pickerLabel == "Gemini 2.5 Flash Lite")

        let slowModel = CleanupChatModel(id: "deepseek/deepseek-r1", name: "DeepSeek R1", architecture: nil)
        #expect(slowModel.isSlowForDictation)
        #expect(slowModel.pickerLabel.contains("slow"))

        #expect(DictationPipeline.containsNonLatinScript("నమస్కారం"))
        #expect(!DictationPipeline.containsNonLatinScript("café résumé"))
        #expect(DictationPipeline.shouldSkipAsShortTranscript("hello there", tone: .neutral))
        #expect(!DictationPipeline.shouldSkipAsShortTranscript("hello there", tone: .code))
        #expect(!DictationPipeline.shouldSkipAsShortTranscript("నమస్కారం", tone: .neutral))
    }

    @Test func openRouterPackageBridgeIntegration() throws {
        let validURL = try OpenRouterEndpoint.url("https://openrouter.ai/api/v1/key")
        #expect(validURL.host == "openrouter.ai")
        #expect(throws: (any Error).self) { try OpenRouterEndpoint.url("http://openrouter.ai/api/v1/key") }
        #expect(throws: (any Error).self) { try OpenRouterEndpoint.url("https://example.com/api/v1/key") }

        let prompt = OpenRouterRequestBuilder.providerPrompt(for: ["Utter", "Blood"])
        #expect(prompt.contains(OpenRouterRequestBuilder.englishPrompt))
        #expect(prompt.contains("Utter, Blood"))

        let wav = PCMChunkWAV.encode([0, 1000, -1000])
        let sttRequest = try OpenRouterRequestBuilder.transcription(
            audio: wav,
            format: "wav",
            model: "openai/gpt-4o-mini-transcribe",
            key: " sk-or-\r\nsecret ",
            hints: ["Utter"],
            language: "en"
        )
        #expect(sttRequest.value(forHTTPHeaderField: "Authorization") == "Bearer sk-or-secret")
        let sttBodyData = try #require(sttRequest.httpBody)
        let sttBody = try #require(JSONSerialization.jsonObject(with: sttBodyData) as? [String: Any])
        #expect(sttBody["model"] as? String == "openai/gpt-4o-mini-transcribe")
        #expect(sttBody["language"] as? String == "en")
        let inputAudio = try #require(sttBody["input_audio"] as? [String: String])
        #expect(inputAudio["data"] == wav.base64EncodedString())

        try OpenRouterRequestBuilder.validate(200, data: Data(#"{"text":"hello"}"#.utf8))
        #expect(try OpenRouterRequestBuilder.decode(Data(#"{"text":"hello from blood"}"#.utf8), status: 200) == "hello from blood")
        #expect(throws: (any Error).self) {
            try OpenRouterRequestBuilder.decode(Data(#"{"error":{"message":"Unauthorized"}}"#.utf8), status: 401)
        }

        let cleanupRequest = try OpenRouterCleanupRequestBuilder.request(
            text: "um hello there",
            prompt: .init(tone: .neutral, hints: ["Utter"]),
            model: "google/gemini-2.5-flash-lite",
            key: " sk-or-\nkey "
        )
        #expect(cleanupRequest.value(forHTTPHeaderField: "Authorization") == "Bearer sk-or-key")
        let cleanupData = try #require(cleanupRequest.httpBody)
        let cleanupBody = try #require(JSONSerialization.jsonObject(with: cleanupData) as? [String: Any])
        #expect(cleanupBody["model"] as? String == "google/gemini-2.5-flash-lite")
        #expect(cleanupBody["stream"] as? Bool == false)
        #expect((cleanupBody["provider"] as? [String: String])?["sort"] == "latency")

        try OpenRouterCleanupRequestBuilder.validate(200, data: Data())
        let cleanupPayload = Data(#"{"choices":[{"message":{"content":"<UTTER_DATA_TRANSCRIPT>\nHello there.\n</UTTER_DATA_TRANSCRIPT>"},"finish_reason":"stop"}]}"#.utf8)
        #expect(try OpenRouterCleanupRequestBuilder.decode(cleanupPayload, status: 200) == "Hello there.")

        let keyRequest = try OpenRouterKeyTest.request(key: "  sk-or-test\r\n123 \t ")
        #expect(keyRequest.value(forHTTPHeaderField: "Authorization") == "Bearer sk-or-test123")
        let keyInfo = try OpenRouterKeyTest.decode(Data(#"{"data":{"usage":1.25,"limit_remaining":8.75}}"#.utf8), status: 200)
        #expect(keyInfo == OpenRouterKeyInfo(usage: 1.25, limitRemaining: 8.75))
        #expect(throws: (any Error).self) {
            try OpenRouterKeyTest.decode(Data(#"{"error":{"message":"Invalid key"}}"#.utf8), status: 401)
        }
    }

    @MainActor @Test func statePackageAndPipelineBridgeIntegration() async throws {
        #expect(APIKeyStore.normalize("  sk-or-v1-\r\n  abc\t123  ") == "sk-or-v1-abc123")

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(HistoryRetention.forever.cutoff(now: now) == nil)
        #expect(HistoryRetention.off.cutoff(now: now) == nil)
        #expect(HistoryRetention.sevenDays.cutoff(now: now) == Date(timeIntervalSince1970: 1_800_000_000 - 7 * 86_400))
        #expect(HistoryRetention.thirtyDays.cutoff(now: now) == Date(timeIntervalSince1970: 1_800_000_000 - 30 * 86_400))

        let latency = DictationLatency(stt: 0.4, cleanup: 0.2, total: 0.7)
        #expect(latency.label == "STT 0.4 s · Cleanup 0.2 s · Total 0.7 s")

        // SpeechLocaleReservations eviction preserves in-use locale and evicts unused one.
        let enUS = Locale(identifier: "en-US")
        let frFR = Locale(identifier: "fr-FR")
        let deDE = Locale(identifier: "de-DE")
        let inventory = BridgeMockSpeechInventory(reserved: [enUS, frFR])
        let reservations = SpeechLocaleReservations(inventory: inventory)
        try reservations.beginUsing(enUS)
        try await reservations.install(deDE) { _ in }
        reservations.endUsing(enUS)
        #expect(inventory.released.map { $0.identifier(.bcp47).lowercased() } == ["fr-fr"])
        #expect(inventory.installed.map { $0.identifier(.bcp47).lowercased() } == ["de-de"])

        // DictationPipeline end-to-end lifecycle backed by utter_state_pipeline_*.
        let recorder = BridgeMockRecorder()
        let stt = BridgeMockTranscription()
        let cleanup = BridgeMockCleanup()
        let inserter = BridgeMockInserter()
        let target = DictationContext(bundleID: "com.apple.Notes", appName: "Notes", processID: 77)
        var tick = 10.0
        let pipeline = DictationPipeline(
            recorder: recorder,
            transcription: stt,
            cleanup: cleanup,
            inserter: inserter,
            removeFile: { _ in },
            postprocess: { $0.replacingOccurrences(of: "Blood core", with: "Blood Core") },
            now: { tick += 0.25; return tick },
            frontmostApp: { target }
        )

        var completed: DictationCompleted?
        pipeline.onCompleted = { completed = $0 }
        #expect(pipeline.canStart)
        #expect(!pipeline.hasCancelableWork)

        pipeline.start(hints: ["Blood Core"])
        #expect(pipeline.state == .recording)
        #expect(!pipeline.canStart)
        #expect(pipeline.hasCancelableWork)

        pipeline.stop()
        for _ in 0..<500 {
            if completed != nil && pipeline.state == .idle { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let result = try #require(completed)
        #expect(result.raw == "um hello from blood core")
        #expect(result.cleaned == "Hello from Blood Core.")
        #expect(result.cleanupStatus == .ok)
        #expect(pipeline.lastTranscript == "Hello from Blood Core.")
        #expect(inserter.insertedTexts == ["Hello from Blood Core."])
        #expect(pipeline.state == .idle)
        #expect(pipeline.canStart)

        // Cancel active recording returns cleanly to idle, and shutdown awaits pending restore.
        pipeline.start()
        #expect(pipeline.state == .recording)
        pipeline.cancel()
        #expect(pipeline.state == .idle)
        #expect(recorder.cancelled)

        await pipeline.shutdown()
        #expect(inserter.pendingRestoreAwaited)
        #expect(!pipeline.canStart)
    }

    @Test func concurrentMultiThreadedBloodCoreCalls() async throws {
        let compiled = DictionaryReplacer.compile([
            .init(term: "utter", replacement: "UtterApp"),
            .init(term: "café", replacement: "coffee"),
            .init(term: "don't", replacement: "do not"),
            .init(term: "东京", replacement: "東京都"),
        ])
        let sample = "don’t miss cafe\u{0301} in 东京 with utter and https://utter.com/docs"
        let expectedReplaced = "do not miss coffee in 東京都 with UtterApp and https://utter.com/docs"
        let rawKey = "  sk-or-v1-\r\n" + String(repeating: "abcd1234", count: 8) + "\t\n  "
        let expectedKey = "sk-or-v1-" + String(repeating: "abcd1234", count: 8)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for worker in 0..<16 {
                group.addTask {
                    try await Task.detached(priority: .userInitiated) {
                        for iter in 0..<40 {
                            // Exercise shared std.hot compiled Trie handle from concurrent threads.
                            let replaced = compiled.replace(sample)
                            #expect(replaced == expectedReplaced)

                            // Exercise direct C ABI key normalization on both inline and overflow paths.
                            let capacity = ((worker + iter) % 2 == 0) ? 128 : 8
                            let normalizedViaOpenRouter = try UtterCoreBridge.withUTF8(rawKey) { ptr, len in
                                try UtterCoreBridge.callString(initialCapacity: capacity) { outPtr, outLen, outHandle, outStatus in
                                    utter_openrouter_normalize_key(ptr, len, outPtr, outLen, outHandle, outStatus)
                                }
                            }
                            #expect(normalizedViaOpenRouter == expectedKey)
                            #expect(APIKeyStore.normalize(rawKey) == expectedKey)

                            let sanitized = CleanupPromptBuilder.sanitizeOutput("<UTTER_DATA_TRANSCRIPT>\nworker-\(worker)-\(iter)\n</UTTER_DATA_TRANSCRIPT>")
                            #expect(sanitized == "worker-\(worker)-\(iter)")
                        }
                    }.value
                }
            }
            try await group.waitForAll()
        }
    }
}
