import AppKit
import Foundation
import Testing
@testable import Utter

@MainActor struct PermissionManagerTests {
    @Test func relaunchHidesBeforeOpeningAndNeverReshowsDuringShutdown() async throws {
        let name = "utter-relaunch-order-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let events = RelaunchEvents()
        let system = TestPermissionSystem()
        system.onOpen = { events.values.append("open") }
        let permissions = PermissionManager(system: system, defaults: defaults)
        let presenter = RelaunchTestPresenter(events: events)
        let model = AppModel(setupPresenter: presenter, permissionManager: permissions, relaunchUI: RelaunchTestUI(events: events))
        model.showSetup(at: .permissions)
        events.values.removeAll()
        permissions.relaunch(setupStep: .permissions)
        #expect(events.values == ["suspend", "hide", "open"])
        #expect(model.isRelaunching && !presenter.isOpen)
        model.reopenMainWindow()
        model.showSetup()
        model.show(.home)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        permissions.onMicrophoneRequestCompleted?()
        permissions.relaunch(setupStep: .permissions)
        system.completeOpen?()
        for _ in 0..<100 where !model.relaunchShutdownComplete { await Task.yield() }
        #expect(model.relaunchShutdownComplete)
        #expect(events.values == ["suspend", "hide", "open", "terminate"])
    }

    @Test func failedReplacementRestoresPriorWindow() async throws {
        let name = "utter-relaunch-failure-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let events = RelaunchEvents()
        let system = TestPermissionSystem()
        system.onOpen = { events.values.append("open") }
        let permissions = PermissionManager(system: system, defaults: defaults)
        let presenter = RelaunchTestPresenter(events: events)
        let model = AppModel(setupPresenter: presenter, permissionManager: permissions, relaunchUI: RelaunchTestUI(events: events))
        model.showSetup(at: .permissions)
        events.values.removeAll()
        permissions.relaunch(setupStep: .permissions)
        system.failOpen?()
        #expect(!model.isRelaunching && presenter.isOpen)
        #expect(events.values == ["suspend", "hide", "open", "show"])
        await model.shutdown()
    }

    @Test func failedAutomaticRelaunchDoesNotRetryUntilUserActs() async throws {
        let name = "utter-auto-relaunch-failure-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let events = RelaunchEvents()
        let system = TestPermissionSystem()
        system.inputGranted = true
        system.onOpen = { events.values.append("open") }
        var time: TimeInterval = 0
        let permissions = PermissionManager(system: system, defaults: defaults, now: { time })
        let presenter = RelaunchTestPresenter(events: events)
        let model = AppModel(setupPresenter: presenter, permissionManager: permissions, relaunchUI: RelaunchTestUI(events: events))
        model.showSetup(at: .permissions)
        permissions.onRefresh = { false }
        events.values.removeAll()
        for _ in 0..<5 { permissions.refresh(); time += 1 }
        #expect(events.values == ["suspend", "hide", "open"])
        #expect(permissions.finishingSetup)
        system.failOpen?()
        #expect(events.values == ["suspend", "hide", "open", "show"])
        #expect(!permissions.finishingSetup)
        #expect(permissions.relaunchError == "Couldn’t restart Utter automatically. Quit and reopen Utter to finish enabling the hotkey.")
        for _ in 0..<10 { permissions.refresh(); time += 1 }
        #expect(events.values.filter { $0 == "open" }.count == 1)
        #expect(!permissions.finishingSetup && presenter.isOpen)
        let nextLaunch = PermissionManager(system: system, defaults: defaults, now: { time })
        nextLaunch.onRefresh = { false }
        nextLaunch.canAutoRelaunch = { true }
        nextLaunch.onAutoRelaunch = { events.values.append("next launch retry") }
        for _ in 0..<5 { nextLaunch.refresh(); time += 1 }
        #expect(events.values.filter { $0 == "next launch retry" }.count == 1)
        permissions.relaunch(setupStep: .permissions)
        #expect(events.values.filter { $0 == "open" }.count == 2)
        #expect(permissions.relaunchError == nil)
        await model.shutdown()
    }

    @Test func manualQuitSavesDestinationWithoutOpeningReplacement() async throws {
        let name = "utter-manual-quit-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let onboarding = OnboardingState(defaults: defaults)
        onboarding.complete()
        let events = RelaunchEvents()
        let system = TestPermissionSystem()
        system.onOpen = { events.values.append("open") }
        let permissions = PermissionManager(system: system, defaults: defaults)
        let presenter = RelaunchTestPresenter(events: events)
        let model = AppModel(setupPresenter: presenter, initialOnboarding: onboarding,
                             permissionManager: permissions, relaunchUI: RelaunchTestUI(events: events))
        model.showSetup(at: .key)
        events.values.removeAll()
        model.quitForManualReopen()
        #expect(events.values == ["terminate"])
        #expect(onboarding.consumeRelaunchDestination() == .setup(.key))
        model.finishSetup()
        events.values.removeAll()
        model.quitForManualReopen()
        #expect(events.values == ["terminate"])
        #expect(onboarding.consumeRelaunchDestination() == .home)
        await model.shutdown()
    }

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
    var onOpen: (() -> Void)?
    var failOpen: (@MainActor () -> Void)?
    var completeOpen: (@MainActor () -> Void)?
    func accessibilityGranted() -> Bool { accessibilityIsGranted }
    func inputMonitoringGranted() -> Bool { inputGranted }
    func requestAccessibility() { accessibilityRequests += 1 }
    func requestInputMonitoring() { inputRequests += 1 }
    func open(_ url: URL) { urls.append(url) }
    func relaunch(destination: OnboardingState.RelaunchDestination, onSuccess: @escaping @MainActor () -> Void, onFailure: @escaping @MainActor () -> Void) {
        onOpen?()
        failOpen = onFailure
        completeOpen = onSuccess
        if case .setup(let step) = destination { relaunchStep = step }
    }
}

@MainActor private final class RelaunchEvents { var values: [String] = [] }
@MainActor private struct RelaunchTestUI: RelaunchUI {
    let events: RelaunchEvents
    func hideWindows() { events.values.append("hide") }
    func terminate() { events.values.append("terminate") }
}
@MainActor private final class RelaunchTestPresenter: SetupWindowPresenting {
    let events: RelaunchEvents
    var isOpen = false
    init(events: RelaunchEvents) { self.events = events }
    func show(model: AppModel) { isOpen = true; events.values.append("show") }
    func suspend() { isOpen = false; events.values.append("suspend") }
    func restoreIfNeeded() { if isOpen { events.values.append("restore") } }
    func restoreAfterPermission() { if isOpen { events.values.append("restore") } }
}
