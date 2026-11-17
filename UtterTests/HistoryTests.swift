import Darwin
import Foundation
import SwiftData
import Testing
@testable import Utter

@MainActor struct HistoryTests {
    private func container() throws -> ModelContainer {
        try ModelContainer(for: DictionaryEntry.self, DictationRecord.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func makeSettings() throws -> (HistorySettings, () -> Void) {
        let name = "utter-history-test-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        let settings = HistorySettings(defaults: defaults)
        settings.retention = .forever
        return (settings, { defaults.removePersistentDomain(forName: name) })
    }

    private func completion(at date: Date, raw: String = "heard", cleaned: String = "written") -> DictationCompleted {
        .init(raw: raw, cleaned: cleaned, app: .init(bundleID: "test.app", appName: "Test App", processID: 1), timestamp: date)
    }

    @Test func productionStoreURLPointsToUtterApplicationSupportWithoutTouchingDisk() throws {
        let support = try #require(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let expected = support.appendingPathComponent("com.rajashekar.utter/PersonalData.store")
        #expect(PersonalDataStore.storeURL().standardizedFileURL == expected.standardizedFileURL)

        let isolatedSupport = FileManager.default.temporaryDirectory.appendingPathComponent("utter-url-test-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: isolatedSupport) }
        let configuration = try PersonalDataStore.persistentConfiguration(applicationSupportDirectory: isolatedSupport)
        #expect(configuration.url.standardizedFileURL == isolatedSupport.appendingPathComponent("com.rajashekar.utter/PersonalData.store").standardizedFileURL)
        #expect(!configuration.isStoredInMemoryOnly)
    }

    @Test func persistentConfigurationEnforcesPermissionsBackupExclusionAndReopensSavedData() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("utter-store-test-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let (settings, cleanupDefaults) = try makeSettings()
        defer { cleanupDefaults() }

        let directory = support.appendingPathComponent("com.rajashekar.utter", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        _ = Darwin.chmod(directory.path, 0o755)

        let configuration = try PersonalDataStore.persistentConfiguration(applicationSupportDirectory: support)
        #expect(try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int == 0o700)
        #expect(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

        do {
            let container = try ModelContainer(for: DictionaryEntry.self, DictationRecord.self, configurations: configuration)
            let store = PersonalDataStore(container: container, settings: settings)
            try store.addEntry(term: "Utter", replacement: nil)
            try store.record(completion(at: Date()))

            let storeURL = configuration.url
            #expect(try FileManager.default.attributesOfItem(atPath: storeURL.path)[.posixPermissions] as? Int == 0o600)
            #expect(try storeURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
            for suffix in ["-wal", "-shm"] {
                let sidecar = URL(fileURLWithPath: storeURL.path + suffix)
                if FileManager.default.fileExists(atPath: sidecar.path) {
                    #expect(try FileManager.default.attributesOfItem(atPath: sidecar.path)[.posixPermissions] as? Int == 0o600)
                    #expect(try sidecar.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
                }
            }
        }
        let reopened = try ModelContainer(for: DictionaryEntry.self, DictationRecord.self, configurations: configuration)
        let store = PersonalDataStore(container: reopened, settings: settings)
        #expect(store.entries.map(\.term) == ["Utter"])
        #expect(store.records.first?.cleanedText == "written")
        #expect(store.available)
    }

    @Test func clearHistoryAndRetentionOffScrubDeletedTranscriptsFromSQLiteAndWAL() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("utter-scrub-test-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let (settings, cleanupDefaults) = try makeSettings()
        defer { cleanupDefaults() }

        let configuration = try PersonalDataStore.persistentConfiguration(applicationSupportDirectory: support)
        let fileContainer = try ModelContainer(for: DictionaryEntry.self, DictationRecord.self, configurations: configuration)
        let store = PersonalDataStore(container: fileContainer, settings: settings)
        let storeURL = configuration.url

        func allStoreBytesContain(_ needle: String) throws -> Bool {
            let token = Data(needle.utf8)
            for path in [storeURL.path, storeURL.path + "-wal", storeURL.path + "-shm"]
            where FileManager.default.fileExists(atPath: path) {
                let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
                if bytes.range(of: token) != nil { return true }
            }
            return false
        }

        let secret1Raw = "SECRET_RAW_CLEAR_847291"
        let secret1Clean = "SECRET_CLEAN_CLEAR_847291"
        try store.addEntry(term: "kept-term", replacement: "KeptTerm")
        try store.record(completion(at: Date(), raw: secret1Raw, cleaned: secret1Clean))
        #expect(try allStoreBytesContain(secret1Raw))
        #expect(try allStoreBytesContain(secret1Clean))

        try store.clearHistory()
        #expect(store.records.isEmpty)
        #expect(store.entries.map(\.term) == ["kept-term"])
        #expect(try !allStoreBytesContain(secret1Raw))
        #expect(try !allStoreBytesContain(secret1Clean))

        let secret2Raw = "SECRET_RAW_RETENTION_OFF_551902"
        let secret2Clean = "SECRET_CLEAN_RETENTION_OFF_551902"
        try store.record(completion(at: Date(), raw: secret2Raw, cleaned: secret2Clean))
        #expect(try allStoreBytesContain(secret2Raw))
        #expect(try allStoreBytesContain(secret2Clean))

        store.settings.retention = .off
        try store.prune()
        #expect(store.records.isEmpty)
        #expect(try !allStoreBytesContain(secret2Raw))
        #expect(try !allStoreBytesContain(secret2Clean))
        #expect(try FileManager.default.attributesOfItem(atPath: storeURL.path)[.posixPermissions] as? Int == 0o600)
    }

    @Test func errorMessageClearsAfterSuccessfulOperations() throws {
        let (settings, cleanupDefaults) = try makeSettings()
        defer { cleanupDefaults() }
        let store = PersonalDataStore(container: try container(), settings: settings)
        store.errorMessage = "Transient disk warning"
        try store.addEntry(term: "Utter", replacement: nil)
        #expect(store.errorMessage == nil)

        store.errorMessage = "Another transient error"
        store.settings.retention = .off
        try store.record(completion(at: Date()))
        #expect(store.errorMessage == nil)
    }

    @Test func savesCompletionAndReloadsTextMetadataNewestFirst() throws {
        let (settings, cleanupDefaults) = try makeSettings()
        defer { cleanupDefaults() }
        let container = try container()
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
        let (settings, cleanupDefaults) = try makeSettings()
        defer { cleanupDefaults() }
        let container = try container()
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

    @Test func fallbackAndTranscriptionNoticesBehaveSafelyAcrossStateTransitions() async throws {
        let overlay = RecordingOverlay()
        let notice = try #require(CleanupStatus.timedOut.fallbackNotice)
        overlay.showNotice(notice, duration: .milliseconds(80))
        #expect(overlay.model.notice == "Cleanup skipped (timed out). Pasted raw text.")
        try await Task.sleep(for: .milliseconds(140))
        #expect(overlay.model.notice == nil)

        // Starting a recording cancels any active notice, resets level on exit, and never hides active recording.
        overlay.showNotice(notice, duration: .milliseconds(60))
        overlay.show(.recording)
        overlay.model.level = 0.75
        #expect(overlay.model.notice == nil)
        #expect(overlay.model.state == .recording)
        try await Task.sleep(for: .milliseconds(100))
        #expect(overlay.model.state == .recording)

        overlay.show(.transcribing)
        #expect(overlay.model.level == 0)
        overlay.model.transcriptionNotice = "Used OpenRouter fallback."
        overlay.show(.idle)
        #expect(overlay.model.transcriptionNotice == nil)
        #expect(overlay.model.notice == "Used OpenRouter fallback.")

        // Error and recording clear stale transcription notices.
        overlay.model.transcriptionNotice = "Stale fallback notice"
        overlay.show(.error("Microphone unavailable"))
        #expect(overlay.model.transcriptionNotice == nil)
        overlay.show(.idle)
    }

    @Test func permissionsRequestButtonTitleAllowsReRequestingWipedTCCEntries() {
        #expect(PermissionsView.requestButtonTitle(granted: false, requested: false) == "Request Access")
        #expect(PermissionsView.requestButtonTitle(granted: false, requested: true) == "Request Again")
        #expect(PermissionsView.requestButtonTitle(granted: true, requested: false) == nil)
        #expect(PermissionsView.requestButtonTitle(granted: true, requested: true) == nil)
    }

    @Test func olderRecordsHaveNoInventedStatusOrTiming() {
        let record = DictationRecord(timestamp: Date(), rawText: "raw", cleanedText: "clean", appName: "Test")
        #expect(record.cleanupLabel == nil)
        #expect(record.latencyLabel == nil)
    }

    @Test func searchAndDayGroupingMatchCaseInsensitively() throws {
        let (settings, cleanupDefaults) = try makeSettings()
        defer { cleanupDefaults() }
        let store = PersonalDataStore(container: try container(), settings: settings)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        try store.record(completion(at: now.addingTimeInterval(-86_400 * 2), raw: "older raw", cleaned: "older clean"))
        try store.record(completion(at: now, raw: "heard jon smyth", cleaned: "Hello Jon Smith"))
        #expect(DictationRecord.matching(store.records, query: "JON SMYTH").count == 1)
        #expect(DictationRecord.matching(store.records, query: " hello ").count == 1)
        #expect(DictationRecord.matching(store.records, query: "absent").isEmpty)
        #expect(DictationRecord.matching(store.records, query: "  ").count == 2)
        let sections = DictationRecord.groupedByDay(store.records)
        #expect(sections.count == 2)
        #expect(sections[0].day > sections[1].day)
    }

    @Test(arguments: [HistoryRetention.forever, .thirtyDays, .sevenDays, .off])
    func retentionPrunesOnlyExpiredHistory(retention: HistoryRetention) throws {
        let (settings, cleanupDefaults) = try makeSettings()
        defer { cleanupDefaults() }
        let store = PersonalDataStore(container: try container(), settings: settings)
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
        let (settings, cleanupDefaults) = try makeSettings()
        defer { cleanupDefaults() }
        let store = PersonalDataStore(container: try container(), settings: settings)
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
        let (settings, cleanupDefaults) = try makeSettings()
        defer { cleanupDefaults() }
        let container = try container()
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

    @Test func dictionaryCRUDPersistsAndFeedsDesiredHintsAndReplacements() throws {
        let (settings, cleanupDefaults) = try makeSettings()
        defer { cleanupDefaults() }
        let container = try container()
        let store = PersonalDataStore(container: container, settings: settings)
        try store.addEntry(term: "  jon smyth ", replacement: "Jon Smith")
        try store.addEntry(term: "Utter", replacement: "  ")
        #expect(store.hints == ["Jon Smith", "Utter"])
        #expect(!store.hints.contains("jon smyth"))
        #expect(store.replace("JON SMYTH uses Utter") == "Jon Smith uses Utter")
        let reloaded = PersonalDataStore(container: container, settings: settings)
        let entry = try #require(reloaded.entries.first)
        #expect(entry.replacement == "Jon Smith")
        try reloaded.editEntry(entry, term: "jo", replacement: "Jo")
        #expect(reloaded.hints == ["Jo", "Utter"])
        #expect(reloaded.replace("JO") == "Jo")
        try reloaded.deleteEntry(entry)
        #expect(reloaded.entries.count == 1)
        #expect(throws: (any Error).self) { try reloaded.addEntry(term: " \n", replacement: nil) }
    }

    @Test func retentionSettingPersists() throws {
        let name = "utter-retention-test-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let first = HistorySettings(defaults: defaults)
        #expect(first.retention == .thirtyDays)
        first.retention = .sevenDays
        #expect(HistorySettings(defaults: defaults).retention == .sevenDays)
    }
}
