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

    func takeMissingKeyNotice() -> String? {
        guard !defaults.bool(forKey: "hasShownMissingCleanupKeyNotice") else { return nil }
        defaults.set(true, forKey: "hasShownMissingCleanupKeyNotice")
        return "Add an OpenRouter key in Settings for AI cleanup"
    }

    init(defaults: UserDefaults = .standard, onDeviceAvailable: Bool? = nil) {
        self.defaults = defaults
        let available = onDeviceAvailable ?? (AppleFoundationModelsCleanupEngine.unavailableReason() == nil)
        engine = CleanupSelection(rawValue: defaults.string(forKey: "cleanup.engine") ?? "") ?? (available ? .onDevice : .off)
        model = defaults.string(forKey: "cleanup.model") ?? Self.defaultModel
        toneOverrides = (defaults.dictionary(forKey: "cleanup.toneOverrides") as? [String: String] ?? [:])
            .compactMapValues(TonePreset.init(rawValue:))
    }
}
