import AppKit
import AVFoundation
import Foundation
import os
import SwiftData
import Testing
@testable import Utter

private final class CoalescedWarmerProtocol: URLProtocol {
    static let count = OSAllocatedUnfairLock(initialState: 0)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.count.withLock { $0 += 1 }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
private final class ReadyPermissionSystem: PermissionSystem {
    var granted = true
    func accessibilityGranted() -> Bool { granted }
    func inputMonitoringGranted() -> Bool { granted }
    func requestAccessibility() {}
    func requestInputMonitoring() {}
    func open(_ url: URL) {}
    func relaunch() {}
}

@MainActor
struct PerformanceTests {
    @Test func nonBlockingPasteReturnsImmediatelyAndWaitForPendingRestoreRestoresClipboard() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("original user clipboard", forType: .string)

        let inserter = TextInserter(pasteboard: pasteboard, restoreDelay: 0.12)
        let clock = ContinuousClock()
        let start = clock.now
        var posted = false
        try inserter.pasteAndScheduleRestore("dictated text") {
            posted = true
            #expect(pasteboard.string(forType: .string) == "dictated text")
        }
        let elapsed = clock.now - start
        #expect(posted)
        // Must return immediately without blocking on the 120 ms restore timer.
        #expect(elapsed < .milliseconds(50))
        #expect(pasteboard.string(forType: .string) == "dictated text")

        // Shutdown / explicit wait still completes restoration cleanly.
        await inserter.waitForPendingRestore()
        #expect(pasteboard.string(forType: .string) == "original user clipboard")
    }

    @Test func audioWriterZeroDiskModeSkipsFileCreationWhileDeliveringAllConvertedFrames() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("utter-nodisk-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048))
        buffer.frameLength = 2048
        let delivered = OSAllocatedUnfairLock(initialState: 0)

        let writer = try AudioWriter(input: format, url: url, onBuffer: { out in
            let frames = Int(out.frameLength)
            delivered.withLock { $0 += frames }
        }, writeToFile: false)

        for _ in 0..<15 { writer.append(buffer) }
        try writer.finish()

        #expect(!FileManager.default.fileExists(atPath: url.path))
        let totalFrames = delivered.withLock { $0 }
        // 15 * 2048 frames @ 48 kHz = 0.64 s -> ~10,240 frames @ 16 kHz.
        #expect(totalFrames >= 10_100 && totalFrames <= 10_400)
    }

    @Test func openRouterConnectionWarmerCoalescesDuplicatePrewarms() async throws {
        CoalescedWarmerProtocol.count.withLock { $0 = 0 }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CoalescedWarmerProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        OpenRouterConnectionWarmer.shared.prewarm(session: session)
        OpenRouterConnectionWarmer.shared.prewarm(session: session)
        OpenRouterConnectionWarmer.shared.prewarm(session: session)

        for _ in 0..<500 {
            if CoalescedWarmerProtocol.count.withLock({ $0 >= 1 }) { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        try await Task.sleep(for: .milliseconds(15))
        #expect(CoalescedWarmerProtocol.count.withLock({ $0 }) == 1)
    }

    @Test func permissionManagerBacksOffPollingWhenReady() throws {
        let name = "utter-perm-backoff-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let system = ReadyPermissionSystem()
        system.granted = false
        let manager = PermissionManager(system: system, defaults: defaults)
        manager.onRefresh = { system.granted }

        manager.start()
        defer { manager.stop() }
        #expect(manager.hasActiveTimer)
        #expect(manager.pollIntervalForTesting == 1.0)

        if manager.microphone {
            system.granted = true
            manager.refresh()
            #expect(manager.ready)
            #expect(manager.pollIntervalForTesting == 60.0)
        }
    }

    @Test func speechAudioConverterFastPathConvertsFloat32ToInt16Accurately() throws {
        let inputFormat = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let int16Format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
        let converter = try SpeechAudioConverter(input: inputFormat, output: int16Format)

        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: 4))
        buffer.frameLength = 4
        let ptr = try #require(buffer.floatChannelData?[0])
        ptr[0] = 0.0
        ptr[1] = 0.5
        ptr[2] = -1.0
        ptr[3] = 2.0 // clamped to 1.0

        let outputs = try converter.convert(buffer)
        let out = try #require(outputs.first)
        #expect(out.frameLength == 4)
        let dst = try #require(out.int16ChannelData?[0])
        #expect(dst[0] == 0)
        #expect(abs(Int(dst[1]) - 16384) <= 1)
        #expect(dst[2] == -32767)
        #expect(dst[3] == 32767)
        #expect(try converter.convert(nil).isEmpty)

        // Matching format is zero-copy pass-through.
        let passthrough = try SpeechAudioConverter(input: inputFormat, output: inputFormat)
        let same = try passthrough.convert(buffer)
        #expect(same.count == 1)
        #expect(same[0] === buffer)
    }

    @Test func measureOptimizedSubsystems() async throws {
        let clock = ContinuousClock()
        func ms(_ d: Duration) -> Double {
            Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
        }

        // 1. DictionaryReplacer: 100 rules x ~450-word transcript with URLs, emails, Unicode, CJK
        var rules: [DictionaryReplacer.Rule] = [
            .init(term: "utter", replacement: "UtterApp"),
            .init(term: "café", replacement: "coffee"),
            .init(term: "jon smyth", replacement: "Jon Smith"),
            .init(term: "don't", replacement: "do not"),
            .init(term: "东京", replacement: "東京都")
        ]
        for i in 0..<95 {
            rules.append(.init(term: "customterm\(i) phrase", replacement: "CustomTerm\(i)"))
        }
        let paragraph = "Visit https://utter.com/docs and email dev@utter.io, don’t forget cafe\u{0301} with jon smyth in 东京 while testing utter and customterm12 phrase and src/utter.swift. "
        let transcript = String(repeating: paragraph, count: 25)
        let dictStart = clock.now
        var dictOut = ""
        for _ in 0..<10 {
            dictOut = DictionaryReplacer.replace(transcript, rules: rules)
        }
        let dictMs = ms(clock.now - dictStart) / 10.0
        #expect(dictOut.contains("UtterApp"))

        let compiled = DictionaryReplacer.compile(rules)
        let compiledStart = clock.now
        for _ in 0..<20 {
            _ = compiled.replace(transcript)
        }
        let compiledMs = ms(clock.now - compiledStart) / 20.0

        // 2. requiresEnglishTranslation (1x per dictation now, vs 3x previously)
        let engSample = "I wanted to check if you received the quarterly performance report before the meeting tomorrow afternoon."
        let langStart = clock.now
        for _ in 0..<50 {
            _ = DictationPipeline.requiresEnglishTranslation(engSample)
        }
        let lang1xMs = ms(clock.now - langStart) / 50.0

        // 3. TextInserter.currentPasteKeyCode (cached)
        _ = TextInserter.currentPasteKeyCode()
        let keyStart = clock.now
        var keyCode: CGKeyCode = 0
        for _ in 0..<100 {
            keyCode = TextInserter.currentPasteKeyCode()
        }
        let keyMs = ms(clock.now - keyStart) / 100.0
        #expect(keyCode < 128)

        // 4. AudioWriter (10s stereo 48k -> 16k WAV and zero-disk local mode)
        let wavURL = FileManager.default.temporaryDirectory.appendingPathComponent("utter-bench-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }
        let stereo48k = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))
        let buf = try #require(AVAudioPCMBuffer(pcmFormat: stereo48k, frameCapacity: 2048))
        buf.frameLength = 2048
        let ch = try #require(buf.floatChannelData)
        for c in 0..<2 {
            for f in 0..<2048 { ch[c][f] = 0.2 * sin(Float(f) * 0.05) }
        }
        let audioStart = clock.now
        let writer = try AudioWriter(input: stereo48k, url: wavURL)
        for _ in 0..<235 { writer.append(buf) }
        try writer.finish()
        let audioWavMs = ms(clock.now - audioStart)

        let noDiskURL = FileManager.default.temporaryDirectory.appendingPathComponent("utter-bench-nodisk-\(UUID()).wav")
        let audioNoDiskStart = clock.now
        let noDiskWriter = try AudioWriter(input: stereo48k, url: noDiskURL, writeToFile: false)
        for _ in 0..<235 { noDiskWriter.append(buf) }
        try noDiskWriter.finish()
        let audioNoDiskMs = ms(clock.now - audioNoDiskStart)
        #expect(!FileManager.default.fileExists(atPath: noDiskURL.path))

        // 5. CloudAudioChunker + PCMChunkWAV + OpenRouterRequestBuilder
        let speech30s = [Float](repeating: 0.15, count: 480_000)
        let chunkStart = clock.now
        var chunker = CloudAudioChunker()
        let chunks = chunker.append(speech30s)
        let chunkMs = ms(clock.now - chunkStart)
        let firstChunk = try #require(chunks.first)
        let reqStart = clock.now
        for _ in 0..<5 {
            _ = try OpenRouterRequestBuilder.transcription(
                audio: firstChunk, format: "wav", model: "openai/gpt-4o-mini-transcribe",
                key: "sk-test-key", hints: ["Utter", "SwiftData"]
            )
        }
        let reqMs = ms(clock.now - reqStart) / 5.0

        // 6. PersonalDataStore: 1,000 records -> record() + replace() + groupedByDay()
        let supportDir = FileManager.default.temporaryDirectory.appendingPathComponent("utter-bench-db-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: supportDir) }
        let defaultsName = "utter-bench-defaults-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let histSettings = HistorySettings(defaults: defaults)
        histSettings.retention = .thirtyDays
        let config = try PersonalDataStore.persistentConfiguration(applicationSupportDirectory: supportDir)
        let container = try ModelContainer(for: DictionaryEntry.self, DictationRecord.self, configurations: config)
        let seedContext = ModelContext(container)
        let baseDate = Date()
        for i in 0..<1000 {
            seedContext.insert(DictationRecord(
                timestamp: baseDate.addingTimeInterval(Double(-i * 1200)),
                rawText: "raw transcript number \(i) with some extra words to test storage and search speed",
                cleanedText: "Cleaned transcript number \(i) with some extra words to test storage and search speed.",
                appName: "Notes",
                bundleID: "com.apple.Notes"
            ))
        }
        for i in 0..<100 {
            seedContext.insert(DictionaryEntry(term: "customterm\(i) phrase", replacement: "CustomTerm\(i)"))
        }
        try seedContext.save()

        let store = PersonalDataStore(container: container, settings: histSettings)
        let recordStart = clock.now
        let completed = DictationCompleted(
            raw: "hello world test",
            cleaned: "Hello world test.",
            app: DictationContext(bundleID: "com.apple.Notes", appName: "Notes", processID: 1),
            timestamp: baseDate.addingTimeInterval(1)
        )
        try store.record(completed, now: baseDate.addingTimeInterval(2))
        let recordMs = ms(clock.now - recordStart)

        let groupStart = clock.now
        for _ in 0..<10 {
            let filtered = DictationRecord.matching(store.records, query: "")
            _ = DictationRecord.groupedByDay(filtered)
        }
        let groupMs = ms(clock.now - groupStart) / 10.0

        let storeReplaceStart = clock.now
        for _ in 0..<20 {
            _ = store.replace(transcript)
        }
        let storeReplaceMs = ms(clock.now - storeReplaceStart) / 20.0

        // 7. Non-blocking TextInserter paste path (release-to-ready)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("original clipboard", forType: .string)
        let inserter = TextInserter(pasteboard: pasteboard, restoreDelay: 0.35)
        let pasteStart = clock.now
        try inserter.pasteAndScheduleRestore("hello world") {}
        let nonBlockingPasteMs = ms(clock.now - pasteStart)
        await inserter.waitForPendingRestore()

        // 8. CleanupSettings.init on warm launch
        defaults.set("onDevice", forKey: "cleanup.engine")
        let settingsInitStart = clock.now
        for _ in 0..<20 {
            _ = CleanupSettings(defaults: defaults, applicationSupportDirectory: supportDir)
        }
        let settingsInitMs = ms(clock.now - settingsInitStart) / 20.0

        print("""
        === UTTER AFTER-OPTIMIZATION BENCHMARKS ===
        DictionaryReplacer.replace (uncached 100x4KB): \(String(format: "%.3f", dictMs)) ms
        DictionaryReplacer.Compiled (cached 100x4KB):  \(String(format: "%.3f", compiledMs)) ms
        PersonalDataStore.replace (cached 100x4KB):    \(String(format: "%.3f", storeReplaceMs)) ms
        requiresEnglishTranslation (1x/dictation):     \(String(format: "%.3f", lang1xMs)) ms
        TextInserter.currentPasteKeyCode (cached):     \(String(format: "%.4f", keyMs)) ms
        AudioWriter (10s stereo 48k -> 16k WAV):       \(String(format: "%.3f", audioWavMs)) ms
        AudioWriter (10s stereo 48k zero-disk local):  \(String(format: "%.3f", audioNoDiskMs)) ms
        CloudAudioChunker (30s speech):                \(String(format: "%.3f", chunkMs)) ms
        OpenRouterRequestBuilder (15s WAV JSON):       \(String(format: "%.3f", reqMs)) ms
        PersonalDataStore.record (1000 rows DB):       \(String(format: "%.3f", recordMs)) ms
        DictationRecord.groupedByDay (1000 rows):      \(String(format: "%.3f", groupMs)) ms
        TextInserter non-blocking paste (frontmost):   \(String(format: "%.3f", nonBlockingPasteMs)) ms
        CleanupSettings.init (warm launch):            \(String(format: "%.3f", settingsInitMs)) ms
        ===========================================
        """)
    }
}
