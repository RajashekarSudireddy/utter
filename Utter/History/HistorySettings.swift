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
    func cutoff(now: Date) -> Date? {
        switch self {
        case .forever, .off: nil
        case .thirtyDays: now.addingTimeInterval(-30 * 24 * 60 * 60)
        case .sevenDays: now.addingTimeInterval(-7 * 24 * 60 * 60)
        }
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
