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

@MainActor private final class FakeOnDeviceModel: OnDeviceLanguageModelProviding {
    var availability: SystemLanguageModel.Availability = .available
    var supportedLocales: Set<String> = ["en", "en-us", "en_us"]
    var prewarmLocales: [Locale] = []
    var respondCalls = 0
    var reply = "Cleaned text."

    func supportsLocale(_ locale: Locale) -> Bool {
        let id = locale.identifier.lowercased()
        let lang = locale.language.languageCode?.identifier.lowercased() ?? id
        return supportedLocales.contains(id) || supportedLocales.contains(lang)
    }

    func prewarm(locale: Locale) {
        prewarmLocales.append(locale)
    }

    func respond(instructions: String, prompt: String, locale: Locale) async throws -> String {
        respondCalls += 1
        return reply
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

    @Test func availabilityAndLocaleReasons() {
        #expect(AppleFoundationModelsCleanupEngine.unavailableReason(for: .available, localeSupported: true) == nil)
        #expect(AppleFoundationModelsCleanupEngine.unavailableReason(
            for: .available,
            localeSupported: false,
            locale: Locale(identifier: "th")
        )?.contains("does not support") == true)
        #expect(AppleFoundationModelsCleanupEngine.unavailableReason(for: .unavailable(.appleIntelligenceNotEnabled))?.contains("off") == true)
        #expect(AppleFoundationModelsCleanupEngine.unavailableReason(for: .unavailable(.deviceNotEligible))?.contains("does not support") == true)
        #expect(AppleFoundationModelsCleanupEngine.unavailableReason(for: .unavailable(.modelNotReady))?.contains("not ready") == true)
    }

    @Test func onDeviceCleanupChecksLocaleGuardsContextWindowAndPrewarms() async throws {
        let name = "utter-ondevice-cleanup-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("en", forKey: "sttLanguage")
        let settings = CleanupSettings(defaults: defaults, onDeviceAvailable: true,
                                       applicationSupportDirectory: .temporaryDirectory.appendingPathComponent(name))
        settings.engine = .onDevice
        let fake = FakeOnDeviceModel()
        let selected = SelectedCleanupEngine(
            settings: settings,
            apiKeyStore: APIKeyStore(storage: FakeAPIKeyStorage()),
            onDeviceProvider: fake
        )
        let timed = TimedCleanupEngine(engine: selected)
        let context = DictationContext(bundleID: nil, appName: "Notes", processID: 1)

        timed.prewarm()
        #expect(fake.prewarmLocales.map(\.identifier) == ["en"])

        fake.reply = "<UTTER_DATA_TRANSCRIPT>\nHello world.\n</UTTER_DATA_TRANSCRIPT>"
        #expect(try await timed.clean("um hello world", context: context) == "Hello world.")
        #expect(fake.respondCalls == 1)

        // Transcripts > 8,000 characters fail fast instead of overflowing the 4,096-token context window.
        let oversized = String(repeating: "a", count: AppleFoundationModelsCleanupEngine.maximumTranscriptCharacters + 1)
        do {
            _ = try await selected.onDevice.clean(oversized, context: context)
            Issue.record("Expected context-length guard error")
        } catch {
            #expect(error.localizedDescription.contains("too long"))
        }
        #expect(fake.respondCalls == 1)

        // Unsupported dictation language skips prewarm and throws an actionable locale error.
        defaults.set("th", forKey: "sttLanguage")
        timed.prewarm()
        #expect(fake.prewarmLocales.count == 1)
        do {
            _ = try await selected.onDevice.clean("สวัสดีครับ", context: context)
            Issue.record("Expected unsupported locale error")
        } catch {
            #expect(error.localizedDescription.contains("does not support"))
        }
        #expect(fake.respondCalls == 1)

        // Off engine does not prewarm on-device session.
        defaults.set("en", forKey: "sttLanguage")
        settings.engine = .off
        timed.prewarm()
        #expect(fake.prewarmLocales.count == 1)
    }
}
