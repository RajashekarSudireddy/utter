import Foundation
import Testing
@testable import Utter

@MainActor struct CleanupDefaultsMigrationTests {
    @Test(arguments: ["preferences", "cloudFallbackPreference", "appData"])
    func existingInstallationWithUnsavedCleanupKeepsOff(evidence: String) throws {
        let name = "utter-upgrade-defaults-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: support)
        }
        if evidence == "preferences" {
            defaults.set("rightOption", forKey: "hotkey")
        } else if evidence == "cloudFallbackPreference" {
            defaults.set(true, forKey: "cloudFallbackEnabled")
        } else {
            // Even a user who changed no preferences has this directory from the old app.
            try FileManager.default.createDirectory(at: support.appendingPathComponent("com.rajashekar.utter"),
                                                    withIntermediateDirectories: true)
        }
        #expect(defaults.object(forKey: "cleanup.engine") == nil)
        let settings = AppSettings(defaults: defaults, onDeviceCleanupAvailable: true,
                                   applicationSupportDirectory: support)
        #expect(settings.cleanup.engine == .off)
        #expect(defaults.string(forKey: "cleanup.engine") == "off")
        let restored = AppSettings(defaults: defaults, onDeviceCleanupAvailable: true,
                                   applicationSupportDirectory: support)
        #expect(restored.cleanup.engine == .off)
    }

    @Test(arguments: [false, true])
    func freshInstallChoicePersistsAfterAppDataIsCreated(available: Bool) throws {
        let name = "utter-fresh-defaults-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: support)
        }
        let settings = AppSettings(defaults: defaults, onDeviceCleanupAvailable: available,
                                   applicationSupportDirectory: support)
        let expected: CleanupSelection = available ? .onDevice : .off
        #expect(settings.cleanup.engine == expected)
        #expect(defaults.string(forKey: "cleanup.engine") == expected.rawValue)
        try FileManager.default.createDirectory(at: support.appendingPathComponent("com.rajashekar.utter"),
                                                withIntermediateDirectories: true)
        // Later data creation or availability changes must not silently change the saved choice.
        let restored = AppSettings(defaults: defaults, onDeviceCleanupAvailable: !available,
                                   applicationSupportDirectory: support)
        #expect(restored.cleanup.engine == expected)
    }

    @Test(arguments: CleanupSelection.allCases)
    func explicitCleanupChoiceIsPreserved(choice: CleanupSelection) throws {
        let name = "utter-saved-defaults-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(choice.rawValue, forKey: "cleanup.engine")
        let settings = AppSettings(defaults: defaults, onDeviceCleanupAvailable: true,
                                   applicationSupportDirectory: .temporaryDirectory.appendingPathComponent(name))
        #expect(settings.cleanup.engine == choice)
    }
}
