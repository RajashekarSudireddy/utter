import Foundation

struct UsageStats {
    let todayWords: Int
    let weekWords: Int
    let allWords: Int
    let count: Int
    let averageLatency: Double?
    let timeSaved: Double

    init(records: [DictationRecord], now: Date = Date(), calendar: Calendar = .current) {
        func words(_ record: DictationRecord) -> Int { record.cleanedText.split(whereSeparator: \.isWhitespace).count }
        let today = calendar.startOfDay(for: now)
        let week = calendar.date(byAdding: .day, value: -6, to: today) ?? today
        todayWords = records.filter { $0.timestamp >= today && $0.timestamp <= now }.reduce(0) { $0 + words($1) }
        weekWords = records.filter { $0.timestamp >= week && $0.timestamp <= now }.reduce(0) { $0 + words($1) }
        allWords = records.reduce(0) { $0 + words($1) }
        count = records.count
        let latencies = records.compactMap(\.releaseToPasteSeconds)
        averageLatency = latencies.isEmpty ? nil : latencies.reduce(0, +) / Double(latencies.count)
        let timed = records.filter { $0.durationSeconds != nil }
        timeSaved = max(0, Double(timed.reduce(0) { $0 + words($1) }) / 40 * 60 - timed.compactMap(\.durationSeconds).reduce(0, +))
    }
}
