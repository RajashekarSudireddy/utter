import Foundation
import Observation

enum HistoryRetention: String, CaseIterable, Identifiable, Sendable {
    case forever, thirtyDays, sevenDays, off
    var id: String { rawValue }
    var title: String {
        switch self {
        case .forever: "Forever"
        case .thirtyDays: "30 days"
        case .sevenDays: "7 days"
        case .off: "Off"
        }
    }
    private var coreCode: UInt8 {
        switch self {
        case .forever: 0
        case .thirtyDays: 1
        case .sevenDays: 2
        case .off: 3
        }
    }
    func cutoff(now: Date) -> Date? {
        UtterCoreBridge.ensureThread()
        var cutoffEpoch: Double = 0
        guard utter_state_retention_cutoff(coreCode, now.timeIntervalSince1970, &cutoffEpoch) else {
            return nil
        }
        return Date(timeIntervalSince1970: cutoffEpoch)
    }
}

@MainActor @Observable final class HistorySettings {
    private let defaults: UserDefaults
    var retention: HistoryRetention { didSet { defaults.set(retention.rawValue, forKey: "historyRetention") } }
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        retention = HistoryRetention(rawValue: defaults.string(forKey: "historyRetention") ?? "") ?? .thirtyDays
    }
}
