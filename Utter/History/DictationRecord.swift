import Foundation
import SwiftData

@Model final class DictationRecord {
    @Attribute(.unique) var id: UUID
    var timestamp: Date
    var rawText: String
    var cleanedText: String
    var appName: String
    var bundleID: String?
    var durationSeconds: Double?
    var cleanupStatus: String?
    var sttSeconds: Double?
    var cleanupSeconds: Double?
    var releaseToPasteSeconds: Double?

    init(id: UUID = UUID(), timestamp: Date, rawText: String, cleanedText: String,
         appName: String, bundleID: String? = nil, durationSeconds: Double? = nil,
         cleanupStatus: CleanupStatus? = nil, latency: DictationLatency? = nil) {
        self.id = id; self.timestamp = timestamp; self.rawText = rawText; self.cleanedText = cleanedText
        self.appName = appName; self.bundleID = bundleID; self.durationSeconds = durationSeconds
        self.cleanupStatus = cleanupStatus?.rawValue
        self.sttSeconds = latency?.stt; self.cleanupSeconds = latency?.cleanup
        self.releaseToPasteSeconds = latency?.total
    }
}

extension DictationRecord {
    var cleanupLabel: String? {
        cleanupStatus.flatMap(CleanupStatus.init(rawValue:))?.label
    }
    var latencyLabel: String? {
        guard let sttSeconds, let cleanupSeconds, let releaseToPasteSeconds else { return nil }
        return DictationLatency(stt: sttSeconds, cleanup: cleanupSeconds, total: releaseToPasteSeconds).label
    }

    static func matching(_ records: [DictationRecord], query: String) -> [DictationRecord] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return records }
        return records.filter {
            $0.rawText.localizedStandardContains(query) || $0.cleanedText.localizedStandardContains(query)
        }
    }

    static func groupedByDay(_ records: [DictationRecord], calendar: Calendar = .current) -> [(day: Date, records: [DictationRecord])] {
        var buckets: [Date: [DictationRecord]] = [:]
        for record in records {
            let day = calendar.startOfDay(for: record.timestamp)
            buckets[day, default: []].append(record)
        }
        return buckets
            .map { (day: $0.key, records: $0.value) }
            .sorted { $0.day > $1.day }
    }
}
