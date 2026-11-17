import Foundation
import Testing
@testable import Utter

@MainActor struct PermissionManagerTests {
    @Test func requestsOnlyOpenSettingsOnLaterAttempt() throws {
        let name = "utter-permissions-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let system = TestPermissionSystem()
        let permissions = PermissionManager(system: system, defaults: defaults)
        permissions.requestInputMonitoring()
        permissions.requestAccessibility()
        #expect(system.inputRequests == 1)
        #expect(system.accessibilityRequests == 1)
        #expect(system.urls.isEmpty)
        let restored = PermissionManager(system: system, defaults: try #require(UserDefaults(suiteName: name)))
        #expect(restored.inputMonitoringRequested && restored.accessibilityRequested)
        restored.requestInputMonitoring()
        restored.requestAccessibility()
        #expect(system.inputRequests == 1)
        #expect(system.accessibilityRequests == 1)
        #expect(system.urls.map(\.absoluteString) == [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ])
        system.inputGranted = true
        system.accessibilityIsGranted = true
        restored.requestInputMonitoring()
        restored.requestAccessibility()
        #expect(system.urls.count == 2)
        #expect(system.inputRequests == 1 && system.accessibilityRequests == 1)
    }

    @Test func grantedPermissionsDoNothingAndRelaunchIsForwarded() throws {
        let name = "utter-permissions-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let system = TestPermissionSystem()
        system.inputGranted = true
        system.accessibilityIsGranted = true
        let permissions = PermissionManager(system: system, defaults: defaults)
        permissions.requestInputMonitoring()
        permissions.requestAccessibility()
        #expect(system.urls.isEmpty)
        #expect(system.inputRequests == 0 && system.accessibilityRequests == 0)
        permissions.refresh()
        #expect(permissions.needsRelaunch)
        permissions.onRefresh = { true }
        permissions.refresh()
        #expect(!permissions.needsRelaunch)
        permissions.relaunch(setupStep: .permissions)
        #expect(system.relaunchStep == .permissions)
    }

    @Test func startInvalidatesExistingTimerAndRelaunchPreventsDuplicates() throws {
        let name = "utter-permissions-relaunch-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let system = TestPermissionSystem()
        system.deferRelaunchCompletion = true
        let permissions = PermissionManager(system: system, defaults: defaults)

        permissions.start()
        #expect(permissions.hasActiveTimer)
        permissions.start()
        #expect(permissions.hasActiveTimer)
        permissions.stop()
        #expect(!permissions.hasActiveTimer)

        // Rapid double-click on relaunch must only invoke system.relaunch once.
        permissions.relaunch(setupStep: .permissions)
        permissions.relaunch(setupStep: .permissions)
        #expect(permissions.isRelaunching)
        #expect(system.relaunchCount == 1)

        // Failed launch resets isRelaunching and clears persisted relaunch step so user can retry.
        system.relaunchCompletion?(false)
        #expect(!permissions.isRelaunching)
        #expect(OnboardingState(defaults: defaults).consumeRelaunchStep() == nil)

        permissions.relaunch(setupStep: .tryIt)
        #expect(system.relaunchCount == 2)
        #expect(system.relaunchStep == .tryIt)
        system.relaunchCompletion?(true)
        #expect(permissions.isRelaunching)
    }
}

@MainActor private final class TestPermissionSystem: PermissionSystem {
    var inputGranted = false
    var accessibilityIsGranted = false
    var inputRequests = 0
    var accessibilityRequests = 0
    var urls: [URL] = []
    var relaunchStep: OnboardingState.Step?
    var relaunchCount = 0
    var deferRelaunchCompletion = false
    var relaunchCompletion: (@MainActor (Bool) -> Void)?
    func accessibilityGranted() -> Bool { accessibilityIsGranted }
    func inputMonitoringGranted() -> Bool { inputGranted }
    func requestAccessibility() { accessibilityRequests += 1 }
    func requestInputMonitoring() { inputRequests += 1 }
    func open(_ url: URL) { urls.append(url) }
    func relaunch(setupStep: OnboardingState.Step) {
        relaunchStep = setupStep
        relaunchCount += 1
    }
    func relaunch(setupStep: OnboardingState.Step, completion: @escaping @MainActor (Bool) -> Void) {
        relaunchStep = setupStep
        relaunchCount += 1
        if deferRelaunchCompletion {
            relaunchCompletion = completion
        } else {
            completion(true)
        }
    }
}
