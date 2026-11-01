import Foundation
import Observation

@MainActor @Observable final class OnboardingState {
    enum Step: Int, CaseIterable {
        case welcome, permissions, transcription, key, tryIt
        var title: String {
            switch self {
            case .welcome: "Welcome to Utter"
            case .permissions: "Allow dictation"
            case .transcription: "Choose transcription"
            case .key: "Add an OpenRouter key"
            case .tryIt: "Try it"
            }
        }
    }
    private let defaults: UserDefaults
    var step: Step = .welcome
    var didDictate = false
    private(set) var hasCompletedOnboarding: Bool

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        hasCompletedOnboarding = defaults.bool(forKey: "hasCompletedOnboarding")
    }
    func next() { step = Step(rawValue: step.rawValue + 1) ?? .tryIt }
    func back() { step = Step(rawValue: step.rawValue - 1) ?? .welcome }
    func reopen(at step: Step = .welcome) { self.step = step; didDictate = false }
    func complete() {
        hasCompletedOnboarding = true
        defaults.set(true, forKey: "hasCompletedOnboarding")
    }
}
