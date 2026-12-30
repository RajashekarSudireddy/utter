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
        guard !records.isEmpty else { return [] }
        // Fast sequential grouping with cached day bounds avoids repeated ICU Calendar.startOfDay calls.
        var orderedSections: [(day: Date, records: [DictationRecord])] = []
        var bucketIndexByDay: [Date: Int] = [:]
        var isDescending = true
        var currentDayStart: Date?
        var currentDayEnd: Date?
        var currentIndex = -1

        for record in records {
            let ts = record.timestamp
            if let start = currentDayStart, let end = currentDayEnd, ts >= start && ts < end {
                orderedSections[currentIndex].records.append(record)
                continue
            }
            let day = calendar.startOfDay(for: ts)
            let nextDay = calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400)
            currentDayStart = day
            currentDayEnd = nextDay
            if let existingIndex = bucketIndexByDay[day] {
                orderedSections[existingIndex].records.append(record)
                currentIndex = existingIndex
            } else {
                if let previousDay = orderedSections.last?.day, day > previousDay {
                    isDescending = false
                }
                let newIndex = orderedSections.count
                bucketIndexByDay[day] = newIndex
                orderedSections.append((day: day, records: [record]))
                currentIndex = newIndex
            }
        }
        return isDescending ? orderedSections : orderedSections.sorted { $0.day > $1.day }
    }
}
