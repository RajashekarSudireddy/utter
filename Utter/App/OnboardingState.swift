import Foundation
import Observation

@MainActor @Observable final class OnboardingState {
    private static let relaunchKey = "settings.reopenAfterRelaunch"

    private let defaults: UserDefaults
    var didDictate = false
    private(set) var hasCompletedOnboarding: Bool

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        hasCompletedOnboarding = defaults.bool(forKey: "hasCompletedOnboarding")
    }

    static func saveRelaunchFlag(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: relaunchKey)
        defaults.synchronize()
    }

    static func clearRelaunchFlag(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: relaunchKey)
        defaults.synchronize()
    }

    func consumeRelaunchFlag() -> Bool {
        let shouldReopen = defaults.bool(forKey: Self.relaunchKey)
        Self.clearRelaunchFlag(defaults: defaults)
        return shouldReopen
    }

    func complete() {
        hasCompletedOnboarding = true
        defaults.set(true, forKey: "hasCompletedOnboarding")
        defaults.removeObject(forKey: "onboardingStep")
    }
}
