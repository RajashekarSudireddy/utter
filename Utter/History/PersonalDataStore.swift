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
    var errorMessage: String?
    var available: Bool { context != nil }
    var hints: [String] {
        DictionaryHints.bounded(entries.map { normalized($0.replacement) ?? $0.term })
    }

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
        try change { $0.insert(DictionaryEntry(term: term, replacement: normalized(replacement))) }
    }
    func editEntry(_ entry: DictionaryEntry, term: String, replacement: String?) throws {
        let term = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { throw UtterError.message("Enter a dictionary term.") }
        try change { _ in entry.term = term; entry.replacement = normalized(replacement) }
    }
    func deleteEntry(_ entry: DictionaryEntry) throws { try change { $0.delete(entry) } }

    func replace(_ text: String) -> String {
        DictionaryReplacer.replace(text, rules: entries.compactMap { entry in
            normalized(entry.replacement).map { .init(term: entry.term, replacement: $0) }
        })
    }

    func record(_ completed: DictationCompleted, now: Date = Date()) throws {
        guard settings.retention != .off else {
            if available { errorMessage = nil }
            return
        }
        var deletedAny = false
        try change(compactAfterSave: { deletedAny }) { context in
            context.insert(DictationRecord(timestamp: completed.timestamp, rawText: completed.raw,
                                           cleanedText: completed.cleaned, appName: completed.app.appName,
                                           bundleID: completed.app.bundleID, cleanupStatus: completed.cleanupStatus,
                                           latency: completed.latency))
            deletedAny = try prune(in: context, now: now)
        }
    }

    func prune(now: Date = Date()) throws {
        var deletedAny = false
        let forceCompact = settings.retention == .off
        try change(compactAfterSave: { forceCompact || deletedAny }) { context in
            deletedAny = try prune(in: context, now: now)
        }
    }

    func deleteRecord(_ record: DictationRecord) throws {
        try change(compactAfterSave: { true }) { $0.delete(record) }
    }

    func clearHistory() throws {
        try change(compactAfterSave: { true }) { context in
            for record in try context.fetch(FetchDescriptor<DictationRecord>()) { context.delete(record) }
        }
    }

    @discardableResult
    private func prune(in context: ModelContext, now: Date) throws -> Bool {
        let cutoff = settings.retention.cutoff(now: now)
        var deletedAny = false
        for record in try context.fetch(FetchDescriptor<DictationRecord>()) {
            if settings.retention == .off || cutoff.map({ record.timestamp < $0 }) == true {
                context.delete(record)
                deletedAny = true
            }
        }
        return deletedAny
    }

    private func normalized(_ replacement: String?) -> String? {
        guard let replacement = replacement?.trimmingCharacters(in: .whitespacesAndNewlines), !replacement.isEmpty else { return nil }
        return replacement
    }

    private func change(compactAfterSave: () -> Bool = { false }, _ mutation: (ModelContext) throws -> Void) throws {
        guard let context else { throw UtterError.message(errorMessage ?? "Personal data is unavailable.") }
        do {
            try mutation(context)
            try context.save()
            if compactAfterSave() {
                compactPersistentStores()
            }
            hardenPersistentStores()
            try reload()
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
    }

    private func hardenPersistentStores() {
        guard let container else { return }
        for configuration in container.configurations where !configuration.isStoredInMemoryOnly {
            Self.hardenStoreFiles(at: configuration.url)
        }
    }

    private func compactPersistentStores() {
        guard let container else { return }
        for configuration in container.configurations where !configuration.isStoredInMemoryOnly {
            Self.compactSQLiteStore(at: configuration.url)
        }
    }

    static func compactSQLiteStore(at storeURL: URL) {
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
