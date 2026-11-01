import Foundation
import SwiftData
import Testing
@testable import Utter

@MainActor struct HistoryTests {
    private func container() throws -> ModelContainer {
        try ModelContainer(for: DictionaryEntry.self, DictationRecord.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }
    private func settings() -> HistorySettings {
        let defaults = UserDefaults(suiteName: "utter-history-test-\(UUID())")!
        let settings = HistorySettings(defaults: defaults)
        settings.retention = .forever
        return settings
    }
    private func completion(at date: Date, raw: String = "heard", cleaned: String = "written") -> DictationCompleted {
        .init(raw: raw, cleaned: cleaned, app: .init(bundleID: "test.app", appName: "Test App", processID: 1), timestamp: date)
    }

    @Test func productionConfigurationUsesUtterApplicationSupportDirectory() throws {
        let configuration = try PersonalDataStore.persistentConfiguration()
        let support = try #require(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let expected = support.appendingPathComponent("com.rajashekar.utter/PersonalData.store")
        #expect(configuration.url.standardizedFileURL == expected.standardizedFileURL)
        #expect(!configuration.isStoredInMemoryOnly)
    }

    @Test func persistentConfigurationCreatesDirectoryAndReopensSavedData() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("utter-store-test-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let configuration = try PersonalDataStore.persistentConfiguration(applicationSupportDirectory: support)
        #expect(FileManager.default.fileExists(atPath: configuration.url.deletingLastPathComponent().path))
        do {
            let container = try ModelContainer(for: DictionaryEntry.self, DictationRecord.self, configurations: configuration)
            let store = PersonalDataStore(container: container, settings: settings())
            try store.addEntry(term: "Utter", replacement: nil)
            try store.record(completion(at: Date()))
        }
        let reopened = try ModelContainer(for: DictionaryEntry.self, DictationRecord.self, configurations: configuration)
        let store = PersonalDataStore(container: reopened, settings: settings())
        #expect(store.entries.map(\.term) == ["Utter"])
        #expect(store.records.first?.cleanedText == "written")
        #expect(store.available)
    }

    @Test func savesCompletionAndReloadsTextMetadataNewestFirst() throws {
        let container = try container(), settings = settings()
        let store = PersonalDataStore(container: container, settings: settings)
        let now = Date()
        try store.record(completion(at: now.addingTimeInterval(-60)))
        try store.record(completion(at: now, raw: "raw words", cleaned: "clean words"))
        let reloaded = PersonalDataStore(container: container, settings: settings)
        #expect(reloaded.records.count == 2)
        let record = try #require(reloaded.records.first)
        #expect(record.rawText == "raw words")
        #expect(record.cleanedText == "clean words")
        #expect(record.timestamp == now)
        #expect(record.appName == "Test App")
        #expect(record.bundleID == "test.app")
        #expect(record.durationSeconds == nil)
    }
    @Test(arguments: [CleanupStatus.ok, .timedOut, .failed, .shortTranscript, .disabled, .missingKey])
    func persistsStatusAndTimingForHistoryDetail(status: CleanupStatus) throws {
        let container = try container(), settings = settings()
        let store = PersonalDataStore(container: container, settings: settings)
        var completed = completion(at: Date())
        completed.cleanupStatus = status
        completed.latency = .init(stt: 1, cleanup: 0.9, total: 2.1)
        try store.record(completed)
        let reloaded = PersonalDataStore(container: container, settings: settings)
        let record = try #require(reloaded.records.first)
        #expect(record.cleanupStatus == status.rawValue)
        #expect(record.cleanupLabel == status.label)
        #expect(record.latencyLabel == "STT 1.0 s · Cleanup 0.9 s · Total 2.1 s")
        #expect(RecordingOverlay.noticeDuration == .seconds(2))
    }

    @Test func fallbackNoticeIsVisibleAndExpires() async throws {
        let overlay = RecordingOverlay()
        let notice = try #require(CleanupStatus.timedOut.fallbackNotice)
        overlay.showNotice(notice)
        #expect(overlay.model.notice == "Cleanup skipped (timed out). Pasted raw text.")
        try await Task.sleep(for: .milliseconds(2100))
        #expect(overlay.model.notice == nil)
        overlay.showNotice(notice)
        overlay.show(.recording)
        #expect(overlay.model.notice == nil)
        #expect(overlay.model.state == .recording)
        overlay.show(.idle)
    }

    @Test func olderRecordsHaveNoInventedStatusOrTiming() {
        let record = DictationRecord(timestamp: Date(), rawText: "raw", cleanedText: "clean", appName: "Test")
        #expect(record.cleanupLabel == nil)
        #expect(record.latencyLabel == nil)
    }

    @Test func searchMatchesRawOrCleanedCaseInsensitively() throws {
        let store = PersonalDataStore(container: try container(), settings: settings())
        try store.record(completion(at: Date(), raw: "heard jon smyth", cleaned: "Hello Jon Smith"))
        #expect(DictationRecord.matching(store.records, query: "JON SMYTH").count == 1)
        #expect(DictationRecord.matching(store.records, query: " hello ").count == 1)
        #expect(DictationRecord.matching(store.records, query: "absent").isEmpty)
        #expect(DictationRecord.matching(store.records, query: "  ").count == 1)
    }
    @Test(arguments: [HistoryRetention.forever, .thirtyDays, .sevenDays, .off])
    func retentionPrunesOnlyExpiredHistory(retention: HistoryRetention) throws {
        let store = PersonalDataStore(container: try container(), settings: settings())
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        for days in [0, 7, 8, 30, 31] {
            try store.record(completion(at: now.addingTimeInterval(Double(-days * 86400))))
        }
        try store.addEntry(term: "Utter", replacement: nil)
        store.settings.retention = retention
        try store.prune(now: now)
        let expected: Int
        switch retention {
        case .forever: expected = 5
        case .thirtyDays: expected = 4
        case .sevenDays: expected = 2
        case .off: expected = 0
        }
        #expect(store.records.count == expected)
        #expect(store.entries.count == 1)
    }
    @Test func offSkipsSavingAndCompletionPrunesExpiredRecords() throws {
        let store = PersonalDataStore(container: try container(), settings: settings())
        let now = Date()
        store.settings.retention = .off
        try store.record(completion(at: now))
        #expect(store.records.isEmpty)
        store.settings.retention = .forever
        try store.record(completion(at: now.addingTimeInterval(-40 * 86400)))
        store.settings.retention = .sevenDays
        try store.record(completion(at: now), now: now)
        #expect(store.records.count == 1)
        #expect(store.records.first?.timestamp == now)
    }
    @Test func deletionAndClearKeepDictionary() throws {
        let container = try container(), settings = settings()
        let store = PersonalDataStore(container: container, settings: settings)
        try store.addEntry(term: "jon smyth", replacement: "Jon Smith")
        try store.record(completion(at: Date()))
        try store.record(completion(at: Date()))
        try store.deleteRecord(#require(store.records.first))
        #expect(store.records.count == 1)
        try store.clearHistory()
        let reloaded = PersonalDataStore(container: container, settings: settings)
        #expect(reloaded.records.isEmpty)
        #expect(reloaded.entries.count == 1)
    }
    @Test func dictionaryCRUDPersistsAndFeedsHintsAndReplacements() throws {
        let container = try container(), settings = settings()
        let store = PersonalDataStore(container: container, settings: settings)
        try store.addEntry(term: "  jon smyth ", replacement: "Jon Smith")
        try store.addEntry(term: "Utter", replacement: "  ")
        #expect(store.hints == ["jon smyth", "Utter"])
        #expect(store.replace("JON SMYTH uses Utter") == "Jon Smith uses Utter")
        let reloaded = PersonalDataStore(container: container, settings: settings)
        let entry = try #require(reloaded.entries.first)
        #expect(entry.replacement == "Jon Smith")
        try reloaded.editEntry(entry, term: "jo", replacement: "Jo")
        #expect(reloaded.hints == ["jo", "Utter"])
        #expect(reloaded.replace("JO") == "Jo")
        try reloaded.deleteEntry(entry)
        #expect(reloaded.entries.count == 1)
        #expect(throws: (any Error).self) { try reloaded.addEntry(term: " \n", replacement: nil) }
    }
    @Test func retentionSettingPersists() {
        let name = "utter-retention-test-\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let first = HistorySettings(defaults: defaults)
        #expect(first.retention == .thirtyDays)
        first.retention = .sevenDays
        #expect(HistorySettings(defaults: defaults).retention == .sevenDays)
    }
}
