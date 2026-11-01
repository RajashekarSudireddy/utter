import Foundation
import Testing
@testable import Utter

@MainActor struct PermissionManagerTests {
    @Test func retriesTapThenRelaunchesOnceAndNeverDuringRecording() throws {
        let name = "utter-auto-relaunch-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let system = TestPermissionSystem()
        var time: TimeInterval = 0
        var recording = false
        var relaunches = 0
        var tapWorks = false
        let permissions = PermissionManager(system: system, defaults: defaults, now: { time })
        permissions.onRefresh = { tapWorks }
        permissions.canAutoRelaunch = { !recording }
        permissions.onAutoRelaunch = { relaunches += 1 }
        permissions.refresh()
        system.inputGranted = true
        permissions.refresh(); time += 1; permissions.refresh(); time += 1; permissions.refresh()
        #expect(permissions.finishingSetup && relaunches == 0)
        recording = true; time += 2; permissions.refresh()
        #expect(!permissions.finishingSetup && relaunches == 0)
        recording = false
        permissions.refresh(); time += 1; permissions.refresh(); time += 1; permissions.refresh()
        time += 1; permissions.refresh(); #expect(relaunches == 0)
        time += 1; permissions.refresh(); #expect(relaunches == 1)
        permissions.refresh(); #expect(relaunches == 1)
        let restarted = PermissionManager(system: system, defaults: defaults, now: { time })
        restarted.canAutoRelaunch = { true }
        restarted.onRefresh = { false }
        restarted.onAutoRelaunch = { relaunches += 1 }
        for _ in 0..<8 { time += 1; restarted.refresh() }
        #expect(relaunches == 1)
        tapWorks = true; permissions.refresh()
        #expect(!permissions.finishingSetup)
    }

    @Test func automaticRecoveryWaitsForSafeState() throws {
        let name = "utter-safe-relaunch-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let system = TestPermissionSystem()
        system.inputGranted = true
        var time: TimeInterval = 0
        var state: DictationPipeline.State = .idle
        var step: OnboardingState.Step = .permissions
        var showingSetup = true
        var downloading = false
        var relaunches = 0
        let permissions = PermissionManager(system: system, defaults: defaults, now: { time })
        permissions.onRefresh = { false }
        permissions.canAutoRelaunch = {
            RelaunchGate(pipelineIdle: state == .idle, downloading: downloading,
                         setupStep: showingSetup ? step : nil, hasUnsavedInput: false).decision == .relaunchNow
        }
        permissions.onAutoRelaunch = { relaunches += 1 }
        func tick() { permissions.refresh(); time += 1 }
        for busy in [DictationPipeline.State.recording, .transcribing, .cleaning, .inserting] {
            state = busy
            for _ in 0..<6 { tick() }
            #expect(relaunches == 0 && !permissions.finishingSetup)
        }
        state = .idle
        for unsafeStep in [OnboardingState.Step.welcome, .transcription, .key, .tryIt] {
            step = unsafeStep
            for _ in 0..<6 { tick() }
            #expect(relaunches == 0 && !permissions.finishingSetup)
        }
        step = .permissions
        tick(); tick(); tick()
        #expect(permissions.finishingSetup)
        downloading = true
        for _ in 0..<6 { tick() }
        #expect(relaunches == 0 && !permissions.finishingSetup)
        showingSetup = false
        for _ in 0..<6 { tick() }
        #expect(relaunches == 0 && !permissions.finishingSetup)
        downloading = false
        for _ in 0..<6 { tick() }
        #expect(relaunches == 0)
        showingSetup = true
        for _ in 0..<5 { tick() }
        #expect(relaunches == 1)
    }

    @Test func relaunchGateDistinguishesDeferredAndManualRecovery() {
        func decision(idle: Bool = true, downloading: Bool = false, step: OnboardingState.Step? = .permissions,
                      unsaved: Bool = false) -> RelaunchGate.Decision {
            RelaunchGate(pipelineIdle: idle, downloading: downloading, setupStep: step, hasUnsavedInput: unsaved).decision
        }
        #expect(decision() == .relaunchNow)
        #expect(decision(idle: false) == .deferUntilSafe)
        #expect(decision(downloading: true) == .deferUntilSafe)
        #expect(decision(step: .key, unsaved: true) == .manualOnly)
        #expect(decision(step: nil) == .manualOnly)
        #expect(decision(unsaved: true) == .manualOnly)
    }

    @Test func tapRecoveryWithinRetryWindowAvoidsRestart() throws {
        let name = "utter-tap-retry-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let system = TestPermissionSystem()
        system.inputGranted = true
        var tapWorks = false
        var relaunches = 0
        let permissions = PermissionManager(system: system, defaults: defaults)
        permissions.onRefresh = { tapWorks }
        permissions.canAutoRelaunch = { true }
        permissions.onAutoRelaunch = { relaunches += 1 }
        permissions.refresh(); permissions.refresh()
        tapWorks = true; permissions.refresh()
        #expect(permissions.tapAvailable && !permissions.finishingSetup && relaunches == 0)
    }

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

}

@MainActor private final class TestPermissionSystem: PermissionSystem {
    var inputGranted = false
    var accessibilityIsGranted = false
    var inputRequests = 0
    var accessibilityRequests = 0
    var urls: [URL] = []
    var relaunchStep: OnboardingState.Step?
    func accessibilityGranted() -> Bool { accessibilityIsGranted }
    func inputMonitoringGranted() -> Bool { inputGranted }
    func requestAccessibility() { accessibilityRequests += 1 }
    func requestInputMonitoring() { inputRequests += 1 }
    func open(_ url: URL) { urls.append(url) }
    func relaunch(destination: OnboardingState.RelaunchDestination) {
        if case .setup(let step) = destination { relaunchStep = step }
    }
}
