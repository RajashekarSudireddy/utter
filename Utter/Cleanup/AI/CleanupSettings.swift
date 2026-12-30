import Foundation
import Observation

enum CleanupSelection: String, CaseIterable, Identifiable {
    case off, openRouter, onDevice
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: "Off (pass-through)"
        case .openRouter: "OpenRouter"
        case .onDevice: "On-device"
        }
    }
}

@MainActor @Observable final class CleanupSettings {
    static let defaultModel = "google/gemini-2.5-flash-lite"
    private let defaults: UserDefaults
    var engine: CleanupSelection { didSet { defaults.set(engine.rawValue, forKey: "cleanup.engine") } }
    var model: String { didSet { defaults.set(model, forKey: "cleanup.model") } }
    var toneOverrides: [String: TonePreset] {
        didSet { defaults.set(toneOverrides.mapValues(\.rawValue), forKey: "cleanup.toneOverrides") }
    }

    var preferredLocale: Locale {
        Self.preferredLocale(from: defaults)
    }

    private static func preferredLocale(from defaults: UserDefaults) -> Locale {
        let code = (defaults.string(forKey: "sttLanguage") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return code.isEmpty ? .current : Locale(identifier: code)
    }

    func takeMissingKeyNotice(for status: CleanupStatus) -> String? {
        guard status == .missingKey, !defaults.bool(forKey: "hasShownMissingCleanupKeyNotice") else { return nil }
        defaults.set(true, forKey: "hasShownMissingCleanupKeyNotice")
        return "Add an OpenRouter key in Settings for AI cleanup"
    }

    init(defaults: UserDefaults = .standard, onDeviceAvailable: Bool? = nil,
         applicationSupportDirectory: URL = .applicationSupportDirectory) {
        self.defaults = defaults
        model = defaults.string(forKey: "cleanup.model") ?? Self.defaultModel
        toneOverrides = (defaults.dictionary(forKey: "cleanup.toneOverrides") as? [String: String] ?? [:])
            .compactMapValues(TonePreset.init(rawValue:))
        if let savedEngine = CleanupSelection(rawValue: defaults.string(forKey: "cleanup.engine") ?? "") {
            engine = savedEngine
            return
        }
        // Older versions left the Off default unsaved, but created app-support data at launch.
        let hasExistingData = FileManager.default.fileExists(atPath: applicationSupportDirectory
            .appendingPathComponent("com.rajashekar.utter", isDirectory: true).path)
        let hasExistingPreferences = [
            "sttModel", "sttEngine", "cloudFallbackEnabled", "cloudLiveTranscription", "sttLanguage", "hotkey",
            "cleanup.engine", "cleanup.model", "cleanup.toneOverrides", "historyRetention",
            "hasCompletedOnboarding", "hasShownMissingCleanupKeyNotice"
        ].contains { defaults.object(forKey: $0) != nil }
        if hasExistingData || hasExistingPreferences {
            engine = .off
        } else {
            let locale = Self.preferredLocale(from: defaults)
            let available = onDeviceAvailable ?? (AppleFoundationModelsCleanupEngine.unavailableReason(locale: locale) == nil)
            engine = available ? .onDevice : .off
        }
        // Freeze the initial choice before this launch creates app data or saves other settings.
        defaults.set(engine.rawValue, forKey: "cleanup.engine")
    }
}
