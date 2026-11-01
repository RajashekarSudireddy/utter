import Foundation
import Observation

@MainActor @Observable final class AppSettings {
    private let defaults: UserDefaults
    let cleanup: CleanupSettings
    var sttModel: String { didSet { defaults.set(sttModel, forKey: "sttModel") } }
    var hotkey: HotkeyPreset { didSet { defaults.set(hotkey.rawValue, forKey: "hotkey") } }
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        cleanup = CleanupSettings(defaults: defaults)
        sttModel = defaults.string(forKey: "sttModel") ?? "openai/gpt-4o-mini-transcribe"
        hotkey = HotkeyPreset(rawValue: defaults.string(forKey: "hotkey") ?? "") ?? .rightOption
    }
}
