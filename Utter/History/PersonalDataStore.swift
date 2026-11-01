import Foundation
import Observation
import SwiftData

@MainActor @Observable final class PersonalDataStore {
    let settings: HistorySettings
    private let container: ModelContainer?
    private let context: ModelContext?
    private(set) var entries: [DictionaryEntry] = []
    private(set) var records: [DictationRecord] = []
    var errorMessage: String?
    var available: Bool { context != nil }
    var hints: [String] { DictionaryHints.bounded(entries.map(\.term)) }

    init(container: ModelContainer? = nil, settings: HistorySettings? = nil) {
        self.settings = settings ?? HistorySettings()
        do {
            let container = try container ?? ModelContainer(for: DictionaryEntry.self, DictationRecord.self,
                                                            configurations: Self.persistentConfiguration())
            self.container = container
            let context = ModelContext(container)
            context.autosaveEnabled = false
            self.context = context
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
            entry.replacement.map { .init(term: entry.term, replacement: $0) }
        })
    }

    func record(_ completed: DictationCompleted, now: Date = Date()) throws {
        guard settings.retention != .off else { return }
        try change { context in
            context.insert(DictationRecord(timestamp: completed.timestamp, rawText: completed.raw,
                                            cleanedText: completed.cleaned, appName: completed.app.appName,
                                            bundleID: completed.app.bundleID, durationSeconds: completed.durationSeconds, cleanupStatus: completed.cleanupStatus,
                                            latency: completed.latency))
            try prune(in: context, now: now)
        }
    }
    func prune(now: Date = Date()) throws { try change { try prune(in: $0, now: now) } }
    func deleteRecord(_ record: DictationRecord) throws { try change { $0.delete(record) } }
    func clearHistory() throws {
        try change { context in
            for record in try context.fetch(FetchDescriptor<DictationRecord>()) { context.delete(record) }
        }
    }

    private func prune(in context: ModelContext, now: Date) throws {
        let cutoff = settings.retention.cutoff(now: now)
        for record in try context.fetch(FetchDescriptor<DictationRecord>()) {
            if settings.retention == .off || cutoff.map({ record.timestamp < $0 }) == true { context.delete(record) }
        }
    }
    private func normalized(_ replacement: String?) -> String? {
        guard let replacement = replacement?.trimmingCharacters(in: .whitespacesAndNewlines), !replacement.isEmpty else { return nil }
        return replacement
    }
    private func change(_ mutation: (ModelContext) throws -> Void) throws {
        guard let context else { throw UtterError.message(errorMessage ?? "Personal data is unavailable.") }
        do {
            try mutation(context)
            try context.save()
            try reload()
        } catch { context.rollback(); throw error }
    }
    private func reload() throws {
        guard let context else { return }
        entries = try context.fetch(FetchDescriptor<DictionaryEntry>(sortBy: [SortDescriptor(\.createdAt), SortDescriptor(\.term)]))
        records = try context.fetch(FetchDescriptor<DictationRecord>(sortBy: [SortDescriptor(\.timestamp, order: .reverse)]))
    }
}
