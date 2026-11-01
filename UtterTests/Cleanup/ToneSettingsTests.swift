import Foundation
import FoundationModels
import Testing
@testable import Utter

struct ToneMappingTests {
    @Test(arguments: ["com.tinyspeck.slackmacgap", "com.apple.MobileSMS", "com.hnc.Discord", "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram", "org.telegram.desktop"])
    func casual(bundleID: String) { #expect(TonePreset.resolve(bundleID: bundleID) == .casual) }

    @Test(arguments: ["com.apple.mail", "com.microsoft.Outlook"])
    func formal(bundleID: String) { #expect(TonePreset.resolve(bundleID: bundleID) == .formal) }

    @Test(arguments: ["com.apple.dt.Xcode", "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92", "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "com.jetbrains.intellij", "com.jetbrains.pycharm"])
    func code(bundleID: String) { #expect(TonePreset.resolve(bundleID: bundleID) == .code) }

    @Test func defaultsAndOverrides() {
        #expect(TonePreset.resolve(bundleID: nil) == .neutral)
        #expect(TonePreset.resolve(bundleID: "unknown") == .neutral)
        #expect(TonePreset.resolve(bundleID: "com.apple.Terminal.extra") == .neutral)
        #expect(TonePreset.resolve(bundleID: "com.apple.mail", overrides: ["com.apple.mail": .casual]) == .casual)
        #expect(TonePreset.resolve(bundleID: "custom", overrides: ["custom": .code]) == .code)
    }
}

@MainActor struct CleanupSettingsTests {
    @Test func persistsAndResolvesOverrides() throws {
        let name = "utter-cleanup-tests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults, onDeviceCleanupAvailable: false).cleanup
        #expect(AppSettings(defaults: defaults, onDeviceCleanupAvailable: false).sttModel == "openai/gpt-4o-mini-transcribe")
        #expect(settings.engine == .off)
        #expect(settings.model == "google/gemini-2.5-flash-lite")
        settings.engine = .openRouter
        settings.model = "custom/model"
        settings.toneOverrides["com.apple.mail"] = .code
        let restored = AppSettings(defaults: defaults, onDeviceCleanupAvailable: false).cleanup
        #expect(restored.engine == .openRouter)
        #expect(restored.model == "custom/model")
        #expect(TonePreset.resolve(bundleID: "com.apple.mail", overrides: restored.toneOverrides) == .code)
        restored.toneOverrides.removeValue(forKey: "com.apple.mail")
        #expect(AppSettings(defaults: defaults, onDeviceCleanupAvailable: false).cleanup.toneOverrides.isEmpty)
    }

    @Test func availabilityReasons() {
        #expect(AppleFoundationModelsCleanupEngine.unavailableReason(for: .available) == nil)
        #expect(AppleFoundationModelsCleanupEngine.unavailableReason(for: .unavailable(.appleIntelligenceNotEnabled))?.contains("off") == true)
        #expect(AppleFoundationModelsCleanupEngine.unavailableReason(for: .unavailable(.deviceNotEligible))?.contains("does not support") == true)
        #expect(AppleFoundationModelsCleanupEngine.unavailableReason(for: .unavailable(.modelNotReady))?.contains("not ready") == true)
    }
}
