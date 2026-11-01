import Foundation
import Testing
@testable import Utter

@MainActor struct UsageStatsTests {
    @Test func emptyAndMultipleDays() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let empty = UsageStats(records: [], now: now, calendar: calendar)
        #expect(empty.count == 0 && empty.allWords == 0 && empty.averageLatency == nil && empty.timeSaved == 0)
        let today = DictationRecord(timestamp: now, rawText: "", cleanedText: "one two three four", appName: "A", durationSeconds: 2,
                                    latency: .init(stt: 1, cleanup: 1, total: 2))
        let recent = DictationRecord(timestamp: calendar.date(byAdding: .day, value: -3, to: now)!, rawText: "", cleanedText: "five six", appName: "A", durationSeconds: 100,
                                     latency: .init(stt: 2, cleanup: 2, total: 4))
        let old = DictationRecord(timestamp: calendar.date(byAdding: .day, value: -10, to: now)!, rawText: "", cleanedText: "seven", appName: "A")
        let single = UsageStats(records: [today], now: now, calendar: calendar)
        #expect(single.todayWords == 4 && single.timeSaved == 4)
        let stats = UsageStats(records: [today, recent, old], now: now, calendar: calendar)
        #expect(stats.todayWords == 4 && stats.weekWords == 6 && stats.allWords == 7 && stats.count == 3)
        #expect(stats.averageLatency == 3 && stats.timeSaved == 0)
    }
}
