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
    var step: Step = .welcome {
        didSet { defaults.set(step.rawValue, forKey: "onboardingStep") }
    }
    var didDictate = false
    private(set) var hasCompletedOnboarding: Bool

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        hasCompletedOnboarding = defaults.bool(forKey: "hasCompletedOnboarding")
        if !hasCompletedOnboarding, let value = defaults.object(forKey: "onboardingStep") as? Int {
            step = Step(rawValue: value) ?? .welcome
        }
    }
    static func relaunchArgument(for step: Step) -> String { "--utter-setup-step=\(step.rawValue)" }
    static func relaunchStep(arguments: [String]) -> Step? {
        let prefix = "--utter-setup-step="
        guard let argument = arguments.first(where: { $0.hasPrefix(prefix) }),
              let value = Int(argument.dropFirst(prefix.count)) else { return nil }
        return Step(rawValue: value)
    }
    func next() { step = Step(rawValue: step.rawValue + 1) ?? .tryIt }
    func back() { step = Step(rawValue: step.rawValue - 1) ?? .welcome }
    func reopen(at requestedStep: Step? = nil, permissionsReady: Bool = true) {
        if let requestedStep { step = requestedStep }
        else if hasCompletedOnboarding { step = permissionsReady ? .welcome : .permissions }
        didDictate = false
    }
    func complete() {
        hasCompletedOnboarding = true
        defaults.set(true, forKey: "hasCompletedOnboarding")
        defaults.removeObject(forKey: "onboardingStep")
    }
}
