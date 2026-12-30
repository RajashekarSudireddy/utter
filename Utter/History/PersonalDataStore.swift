import Foundation
import Observation
import SQLite3
import SwiftData

@MainActor @Observable final class PersonalDataStore {
    let settings: HistorySettings
    private let container: ModelContainer?
    private let context: ModelContext?
    private(set) var entries: [DictionaryEntry] = []
    private(set) var records: [DictationRecord] = []
    private(set) var entriesVersion = 0
    private(set) var recordsVersion = 0
    @ObservationIgnored private var cachedHints: [String] = []
    @ObservationIgnored private var cachedReplacer = DictionaryReplacer.compile([])
    @ObservationIgnored private var hardenedExistingSidecars = false
    var errorMessage: String?
    var available: Bool { context != nil }
    var hints: [String] { cachedHints }

    init(container: ModelContainer? = nil, settings: HistorySettings? = nil) {
        self.settings = settings ?? HistorySettings()
        do {
            let container = try container ?? ModelContainer(for: DictionaryEntry.self, DictationRecord.self,
                                                            configurations: Self.persistentConfiguration())
            self.container = container
            let context = ModelContext(container)
            context.autosaveEnabled = false
            self.context = context
            hardenPersistentStores()
        } catch {
            self.container = nil; self.context = nil
            errorMessage = "Could not open personal data: \(error.localizedDescription)"
        }
        do { try reload() } catch { errorMessage = error.localizedDescription }
    }

    func addEntry(term: String, replacement: String?) throws {
        let term = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { throw UtterError.message("Enter a dictionary term.") }
        let entry = DictionaryEntry(term: term, replacement: normalized(replacement))
        try saveMutation(hardenAfterSave: !hardenedExistingSidecars) { context in
            context.insert(entry)
        }
        entries.append(entry)
        sortEntries()
        rebuildDictionaryCaches()
    }

    func editEntry(_ entry: DictionaryEntry, term: String, replacement: String?) throws {
        let term = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { throw UtterError.message("Enter a dictionary term.") }
        let normalizedReplacement = normalized(replacement)
        try saveMutation(hardenAfterSave: !hardenedExistingSidecars) { _ in
            entry.term = term
            entry.replacement = normalizedReplacement
        }
        sortEntries()
        rebuildDictionaryCaches()
    }

    func deleteEntry(_ entry: DictionaryEntry) throws {
        try saveMutation(hardenAfterSave: !hardenedExistingSidecars) { context in
            context.delete(entry)
        }
        entries.removeAll { $0.id == entry.id }
        rebuildDictionaryCaches()
    }

    func replace(_ text: String) -> String {
        cachedReplacer.replace(text)
    }

    func record(_ completed: DictationCompleted, now: Date = Date()) throws {
        guard settings.retention != .off else {
            if available { errorMessage = nil }
            return
        }
        let cutoff = settings.retention.cutoff(now: now)
        let newRecord = DictationRecord(
            timestamp: completed.timestamp,
            rawText: completed.raw,
            cleanedText: completed.cleaned,
            appName: completed.app.appName,
            bundleID: completed.app.bundleID,
            cleanupStatus: completed.cleanupStatus,
            latency: completed.latency
        )
        let existingExpired = cutoff.map { expiredTailRecords(before: $0) } ?? []
        let newIsExpired = cutoff.map { newRecord.timestamp < $0 } ?? false
        let hasExpiry = newIsExpired || !existingExpired.isEmpty

        try saveMutation(
            hardenAfterSave: !hardenedExistingSidecars || hasExpiry
        ) { context in
            if !newIsExpired {
                context.insert(newRecord)
            }
            for record in existingExpired {
                context.delete(record)
            }
        }

        if !newIsExpired {
            insertRecordSorted(newRecord)
        }
        if !existingExpired.isEmpty {
            records.removeLast(existingExpired.count)
            compactPersistentStoresAsync()
        }
        recordsVersion += 1
    }

    func prune(now: Date = Date()) throws {
        guard context != nil else { throw UtterError.message(errorMessage ?? "Personal data is unavailable.") }
        if settings.retention == .forever {
            errorMessage = nil
            return
        }
        if settings.retention == .off {
            let needsScrub = !records.isEmpty || persistentStoreHasWALBytes()
            guard needsScrub else {
                errorMessage = nil
                return
            }
            try saveMutation(compactSynchronously: true, hardenAfterSave: true) { ctx in
                try ctx.delete(model: DictationRecord.self)
            }
            records.removeAll(keepingCapacity: false)
            recordsVersion += 1
            return
        }
        guard let cutoff = settings.retention.cutoff(now: now) else {
            errorMessage = nil
            return
        }
        // O(1) fast check when in-memory newest-first array has no records older than cutoff.
        guard let oldest = records.last, oldest.timestamp < cutoff else {
            errorMessage = nil
            return
        }
        let expired = expiredTailRecords(before: cutoff)
        guard !expired.isEmpty else {
            errorMessage = nil
            return
        }
        try saveMutation(compactSynchronously: true, hardenAfterSave: true) { ctx in
            for record in expired {
                ctx.delete(record)
            }
        }
        records.removeLast(expired.count)
        recordsVersion += 1
    }

    func deleteRecord(_ record: DictationRecord) throws {
        try saveMutation(hardenAfterSave: !hardenedExistingSidecars) { context in
            context.delete(record)
        }
        records.removeAll { $0.id == record.id }
        recordsVersion += 1
        compactPersistentStoresAsync()
    }

    func clearHistory() throws {
        try saveMutation(compactSynchronously: true, hardenAfterSave: true) { context in
            try context.delete(model: DictationRecord.self)
        }
        records.removeAll(keepingCapacity: false)
        recordsVersion += 1
    }

    private func expiredTailRecords(before cutoff: Date) -> [DictationRecord] {
        guard !records.isEmpty else { return [] }
        // `records` is maintained sorted newest-first, so expired rows form a contiguous suffix.
        var splitIndex = records.count
        while splitIndex > 0, records[splitIndex - 1].timestamp < cutoff {
            splitIndex -= 1
        }
        guard splitIndex < records.count else { return [] }
        return Array(records[splitIndex...])
    }

    private func normalized(_ replacement: String?) -> String? {
        guard let replacement = replacement?.trimmingCharacters(in: .whitespacesAndNewlines), !replacement.isEmpty else { return nil }
        return replacement
    }

    private func saveMutation(
        compactSynchronously: Bool = false,
        hardenAfterSave: Bool = false,
        _ mutation: (ModelContext) throws -> Void
    ) throws {
        guard let context else { throw UtterError.message(errorMessage ?? "Personal data is unavailable.") }
        do {
            try mutation(context)
            try context.save()
            if compactSynchronously {
                compactPersistentStores()
            }
            if hardenAfterSave || compactSynchronously {
                hardenPersistentStores()
            }
            errorMessage = nil
        } catch {
            context.rollback()
            throw error
        }
    }

    private func reload() throws {
        guard let context else { return }
        entries = try context.fetch(FetchDescriptor<DictionaryEntry>()).sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.term < $1.term
        }
        records = try context.fetch(FetchDescriptor<DictationRecord>()).sorted {
            $0.timestamp > $1.timestamp
        }
        rebuildDictionaryCaches()
        recordsVersion += 1
    }

    private func sortEntries() {
        entries.sort {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.term < $1.term
        }
    }

    private func insertRecordSorted(_ record: DictationRecord) {
        if let first = records.first, record.timestamp >= first.timestamp {
            records.insert(record, at: 0)
            return
        }
        var lo = 0
        var hi = records.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if records[mid].timestamp > record.timestamp {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        records.insert(record, at: lo)
    }

    private func rebuildDictionaryCaches() {
        cachedHints = DictionaryHints.bounded(entries.map { normalized($0.replacement) ?? $0.term })
        let rules = entries.compactMap { entry -> DictionaryReplacer.Rule? in
            normalized(entry.replacement).map { .init(term: entry.term, replacement: $0) }
        }
        cachedReplacer = DictionaryReplacer.compile(rules)
        entriesVersion += 1
    }

    private func hardenPersistentStores() {
        guard let container else { return }
        var sawSidecars = true
        for configuration in container.configurations where !configuration.isStoredInMemoryOnly {
            Self.hardenStoreFiles(at: configuration.url)
            if !FileManager.default.fileExists(atPath: configuration.url.path + "-wal") {
                sawSidecars = false
            }
        }
        hardenedExistingSidecars = sawSidecars
    }

    private func persistentStoreHasWALBytes() -> Bool {
        guard let container else { return false }
        for configuration in container.configurations where !configuration.isStoredInMemoryOnly {
            let walPath = configuration.url.path + "-wal"
            if let attrs = try? FileManager.default.attributesOfItem(atPath: walPath),
               let size = attrs[.size] as? NSNumber, size.int64Value > 0 {
                return true
            }
        }
        return false
    }

    private func compactPersistentStores() {
        guard let container else { return }
        for configuration in container.configurations where !configuration.isStoredInMemoryOnly {
            Self.compactSQLiteStore(at: configuration.url)
        }
    }

    private func compactPersistentStoresAsync() {
        guard let container else { return }
        let urls = container.configurations
            .filter { !$0.isStoredInMemoryOnly }
            .map(\.url)
        guard !urls.isEmpty else { return }
        Task.detached(priority: .utility) {
            for url in urls {
                Self.compactSQLiteStore(at: url)
                Self.hardenStoreFiles(at: url)
            }
        }
    }

    nonisolated static func compactSQLiteStore(at storeURL: URL) {
        guard storeURL.isFileURL,
              storeURL.path != "/dev/null",
              FileManager.default.fileExists(atPath: storeURL.path) else { return }
        var db: OpaquePointer?
        guard sqlite3_open_v2(storeURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close_v2(db) }
            return
        }
        defer { sqlite3_close_v2(db) }
        sqlite3_busy_timeout(db, 2000)
        _ = sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
        _ = sqlite3_exec(db, "VACUUM;", nil, nil, nil)
        _ = sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
    }
}
