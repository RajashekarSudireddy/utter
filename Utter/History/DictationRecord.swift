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
        return records.filter {
            query.isEmpty || $0.rawText.localizedStandardContains(query) || $0.cleanedText.localizedStandardContains(query)
        }
    }
}
