import Foundation
import Testing
@testable import Utter

@MainActor struct PermissionManagerTests {
    @Test func deniedRequestsOpenTheirSettingsPanes() {
        let system = TestPermissionSystem()
        let permissions = PermissionManager(system: system)
        permissions.requestInputMonitoring()
        permissions.requestAccessibility()
        #expect(system.inputRequests == 1)
        #expect(system.accessibilityRequests == 1)
        #expect(system.urls.map(\.absoluteString) == [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ])
    }

    @Test func grantedRequestsDoNotOpenSettingsAndRelaunchIsForwarded() {
        let system = TestPermissionSystem()
        system.grantOnRequest = true
        let permissions = PermissionManager(system: system)
        permissions.requestInputMonitoring()
        permissions.requestAccessibility()
        #expect(system.urls.isEmpty)
        #expect(permissions.needsRelaunch)
        permissions.onRefresh = { true }
        permissions.refresh()
        #expect(!permissions.needsRelaunch)
        permissions.relaunch(setupStep: .permissions)
        #expect(system.relaunchStep == .permissions)
    }
}

@MainActor private final class TestPermissionSystem: PermissionSystem {
    var grantOnRequest = false
    var inputGranted = false
    var accessibilityIsGranted = false
    var inputRequests = 0
    var accessibilityRequests = 0
    var urls: [URL] = []
    var relaunchStep: OnboardingState.Step?
    func accessibilityGranted() -> Bool { accessibilityIsGranted }
    func inputMonitoringGranted() -> Bool { inputGranted }
    func requestAccessibility() { accessibilityRequests += 1; if grantOnRequest { accessibilityIsGranted = true } }
    func requestInputMonitoring() { inputRequests += 1; if grantOnRequest { inputGranted = true } }
    func open(_ url: URL) { urls.append(url) }
    func relaunch(setupStep: OnboardingState.Step) { relaunchStep = setupStep }
}
