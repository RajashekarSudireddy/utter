import Foundation
import Observation

enum TranscriptionSelection: String, CaseIterable, Identifiable {
    case onDevice, openRouter
    var id: String { rawValue }
    var title: String { self == .onDevice ? "On-device (Apple, live)" : "OpenRouter (cloud)" }
}

@MainActor @Observable final class AppSettings {
    private let defaults: UserDefaults
    let cleanup: CleanupSettings
    var sttModel: String { didSet { defaults.set(sttModel, forKey: "sttModel") } }
    var sttEngine: TranscriptionSelection { didSet { defaults.set(sttEngine.rawValue, forKey: "sttEngine") } }
    var cloudFallbackEnabled: Bool { didSet { defaults.set(cloudFallbackEnabled, forKey: "cloudFallbackEnabled") } }
    var cloudLiveTranscription: Bool { didSet { defaults.set(cloudLiveTranscription, forKey: "cloudLiveTranscription") } }
    /// Empty means provider auto-detection; Apple uses the Mac's current locale.
    var sttLanguage: String { didSet { defaults.set(sttLanguage, forKey: "sttLanguage") } }
    var hotkey: HotkeyPreset { didSet { defaults.set(hotkey.rawValue, forKey: "hotkey") } }
    init(defaults: UserDefaults = .standard, onDeviceCleanupAvailable: Bool? = nil,
         applicationSupportDirectory: URL = .applicationSupportDirectory) {
        self.defaults = defaults
        cleanup = CleanupSettings(defaults: defaults, onDeviceAvailable: onDeviceCleanupAvailable,
                                  applicationSupportDirectory: applicationSupportDirectory)
        sttModel = defaults.string(forKey: "sttModel") ?? "openai/gpt-4o-mini-transcribe"
        sttEngine = TranscriptionSelection(rawValue: defaults.string(forKey: "sttEngine") ?? "") ?? .onDevice
        cloudFallbackEnabled = defaults.object(forKey: "cloudFallbackEnabled") as? Bool ?? false
        cloudLiveTranscription = defaults.object(forKey: "cloudLiveTranscription") as? Bool ?? true
        sttLanguage = defaults.string(forKey: "sttLanguage") ?? ""
        hotkey = HotkeyPreset(rawValue: defaults.string(forKey: "hotkey") ?? "") ?? .rightOption
    }
}
