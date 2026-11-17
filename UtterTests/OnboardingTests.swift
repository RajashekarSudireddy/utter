import AppKit
import Foundation
import Testing
@testable import Utter

@MainActor struct OnboardingTests {
    @Test func completionPersistsOnlyWhenFinishedAndSetupCanReopen() throws {
        let name = "utter-onboarding-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let state = OnboardingState(defaults: defaults)
        #expect(!state.hasCompletedOnboarding)
        #expect(state.step == .welcome)
        state.back()
        #expect(state.step == .welcome)
        for step in OnboardingState.Step.allCases.dropFirst() {
            state.next()
            #expect(state.step == step)
            #expect(!state.hasCompletedOnboarding)
        }
        state.next()
        #expect(state.step == .tryIt)
        #expect(!OnboardingState(defaults: defaults).hasCompletedOnboarding)
        state.didDictate = true
        state.complete()
        #expect(OnboardingState(defaults: defaults).hasCompletedOnboarding)
        state.reopen(at: .permissions)
        #expect(state.step == .permissions)
        #expect(!state.didDictate)
        #expect(state.hasCompletedOnboarding)
        state.reopen()
        #expect(state.step == .welcome)
    }

    @Test func progressResumesUntilCompleted() throws {
        let name = "utter-progress-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let fresh = OnboardingState(defaults: defaults)
        #expect(fresh.step == .welcome)
        fresh.next()
        fresh.next()
        fresh.reopen()
        #expect(fresh.step == .transcription)
        let restored = OnboardingState(defaults: defaults)
        #expect(restored.step == .transcription)
        restored.reopen(permissionsReady: false)
        #expect(restored.step == .transcription)
        restored.complete()
        #expect(defaults.object(forKey: "onboardingStep") == nil)
        let completed = OnboardingState(defaults: defaults)
        completed.reopen(permissionsReady: true)
        #expect(completed.step == .welcome)
        completed.reopen(permissionsReady: false)
        #expect(completed.step == .permissions)
    }

    @Test func relaunchReopensStepAfterCompletedOnboarding() async throws {
        let name = "utter-relaunch-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let onboarding = OnboardingState(defaults: defaults)
        onboarding.complete()
        OnboardingState.saveRelaunchStep(.permissions, defaults: defaults)
        let restored = OnboardingState(defaults: try #require(UserDefaults(suiteName: name)))
        let presenter = TestSetupPresenter()
        let model = AppModel(initialOnboarding: restored, setupPresenter: presenter)
        model.presentInitialSetup(permissionsReady: true)
        #expect(presenter.shows == 1)
        #expect(restored.step == .permissions)
        model.presentInitialSetup(permissionsReady: true)
        #expect(presenter.shows == 1)
        #expect(restored.consumeRelaunchStep() == nil)
        await model.shutdown()
    }

    @Test func permissionRefreshDoesNotPresentOrReplaceSetup() async {
        let presenter = TestSetupPresenter()
        let model = AppModel(setupPresenter: presenter)
        model.showSetup()
        #expect(presenter.shows == 1)
        model.permissions.refresh()
        #expect(presenter.shows == 1)
        #expect(presenter.conditionalRestores == 0)
        await model.shutdown()
    }

    @Test func activationUsesConditionalRecovery() async {
        let presenter = TestSetupPresenter()
        let model = AppModel(setupPresenter: presenter)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(presenter.conditionalRestores == 1)
        await model.shutdown()
    }

    @Test func microphoneCompletionUsesConditionalRecovery() async {
        let presenter = TestSetupPresenter()
        let model = AppModel(setupPresenter: presenter)
        model.permissions.onMicrophoneRequestCompleted?()
        #expect(presenter.permissionRestores == 1)
        await model.shutdown()
    }

    @Test func setupRecoveryRespectsApplicationAndWindowFocus() {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 100, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let focus = TestSetupWindowFocus()
        SetupWindowPresenter.recoverIfNeeded(window: window, isOpen: true, focus: focus)
        #expect(focus.recoveries == 0)
        focus.isActive = true
        focus.hasOtherWindow = true
        SetupWindowPresenter.recoverIfNeeded(window: window, isOpen: true, focus: focus)
        #expect(focus.recoveries == 0)
        focus.hasOtherWindow = false
        SetupWindowPresenter.recoverIfNeeded(window: window, isOpen: false, focus: focus)
        #expect(focus.recoveries == 0)
        SetupWindowPresenter.recoverIfNeeded(window: window, isOpen: true, focus: focus)
        #expect(focus.recoveries == 1)
    }

    @Test func permissionRecoveryDoesNotActivateInactiveApp() async {
        let policy = WindowActivationCoordinator(policy: TestActivationPolicy())
        let focus = TestSetupWindowFocus()
        let presenter = SetupWindowPresenter(policy: policy, focus: focus)
        let model = AppModel(setupPresenter: presenter)
        presenter.show(model: model)
        // Simulate the OS ordering out the still-open window after a prompt.
        NSApp.windows.first { $0.title == "Utter Setup" }?.orderOut(nil)
        presenter.restoreAfterPermission()
        #expect(focus.frontRegardless == 1)
        #expect(focus.recoveries == 0)
        NSApp.windows.first { $0.title == "Utter Setup" }?.close()
        await model.shutdown()
    }

    @Test func defaultAppModelIsolatesUnderXCTestAndSkipsLiveEventTap() async throws {
        #expect(AppModel.isRunningTests)
        let system = IsolatedPermissionSystem()
        let name = "utter-isolated-perms-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let permissions = PermissionManager(system: system, defaults: defaults)
        let model = AppModel(permissions: permissions)

        // Default test AppModel uses NoOpSetupWindowPresenter and does not install a live global event tap.
        model.showSetup()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible || $0.title != "Utter Setup" })
        model.permissions.refresh()
        #expect(model.permissions.inputMonitoring)
        #expect(!model.permissions.tapAvailable)

        // In-memory PersonalDataStore works cleanly without touching real Application Support.
        try model.personalData.addEntry(term: "utter", replacement: "Utter")
        #expect(model.personalData.entries.count == 1)
        await model.shutdown()
    }

    @Test func boundedShutdownRepliesOnceEvenWhenShutdownHangs() async {
        var fastReplies = 0
        let fast = UtterAppDelegate.runBoundedShutdown(
            timeout: .seconds(2),
            shutdown: {},
            reply: { fastReplies += 1 }
        )
        await fast.value
        #expect(fastReplies == 1)

        var slowReplies = 0
        var unblock: CheckedContinuation<Void, Never>?
        let hung = UtterAppDelegate.runBoundedShutdown(
            timeout: .milliseconds(25),
            shutdown: { await withCheckedContinuation { unblock = $0 } },
            reply: { slowReplies += 1 }
        )
        for _ in 0..<200 where slowReplies == 0 {
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(slowReplies == 1)
        unblock?.resume()
        await hung.value
        #expect(slowReplies == 1)
    }

    @Test func activationPolicyTracksAllOpenWindows() {
        let policy = TestActivationPolicy()
        let coordinator = WindowActivationCoordinator(policy: policy)
        coordinator.open("setup")
        coordinator.open("history")
        coordinator.open("setup")
        coordinator.close("setup")
        #expect(policy.values == [true])
        coordinator.close("history")
        coordinator.close("history")
        #expect(policy.values == [true, false])
    }

    @Test(arguments: [false, true]) func freshDefaultsNeedNoKey(appleIntelligenceAvailable: Bool) throws {
        let name = "utter-defaults-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let settings = AppSettings(defaults: defaults, onDeviceCleanupAvailable: appleIntelligenceAvailable,
                                   applicationSupportDirectory: support)
        #expect(settings.sttEngine == .onDevice)
        #expect(settings.hotkey == .rightOption)
        #expect(settings.cleanup.engine == (appleIntelligenceAvailable ? .onDevice : .off))
        settings.sttEngine = .openRouter
        settings.cleanup.engine = .openRouter
        let restored = AppSettings(defaults: defaults, onDeviceCleanupAvailable: appleIntelligenceAvailable,
                                   applicationSupportDirectory: support)
        #expect(restored.sttEngine == .openRouter)
        #expect(restored.cleanup.engine == .openRouter)
    }

    @Test(arguments: [CleanupStatus.ok, .timedOut, .failed, .shortTranscript, .disabled])
    func otherCleanupStatusesDoNotConsumeMissingKeyNotice(status: CleanupStatus) throws {
        let name = "utter-key-notice-status-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = CleanupSettings(defaults: defaults)
        #expect(settings.takeMissingKeyNotice(for: status) == nil)
        #expect(!defaults.bool(forKey: "hasShownMissingCleanupKeyNotice"))
        #expect(settings.takeMissingKeyNotice(for: .missingKey) == "Add an OpenRouter key in Settings for AI cleanup")
        #expect(settings.takeMissingKeyNotice(for: .missingKey) == nil)
    }

    @Test func missingKeyNoticeIsShownOnceAcrossLaunches() throws {
        let name = "utter-key-notice-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = CleanupSettings(defaults: defaults)
        #expect(settings.takeMissingKeyNotice(for: .missingKey) == "Add an OpenRouter key in Settings for AI cleanup")
        #expect(settings.takeMissingKeyNotice(for: .missingKey) == nil)
        #expect(CleanupSettings(defaults: defaults).takeMissingKeyNotice(for: .missingKey) == nil)
    }

    @Test func postPasteMissingKeyCompletionDoesNotMaskActiveRecordingOverlay() async throws {
        let name = "utter-postpaste-missingkey-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = AppModel(defaults: defaults)
        let app = DictationContext(bundleID: "com.apple.TextEdit", appName: "TextEdit", processID: 42)
        let completed = DictationCompleted(
            raw: "hello world from utter",
            cleaned: "hello world from utter",
            app: app,
            timestamp: Date(),
            cleanupStatus: .missingKey
        )

        // Simulate Dictation #1's post-paste completion arriving after Dictation #2 has already entered .recording.
        model.overlay.show(.recording)
        model.overlay.model.level = 0.6
        #expect(model.overlay.model.notice == nil)

        // While overlay/pipeline is not .idle, RecordingOverlay refuses to mask active .recording,
        // and AppModel only consumes/displays the missing-key notice when pipeline.state == .idle.
        model.overlay.showNotice("Add an OpenRouter key in Settings for AI cleanup", duration: .seconds(6))
        #expect(model.overlay.model.notice == nil)
        #expect(model.overlay.model.state == .recording)
        #expect(model.overlay.model.level == 0.6)

        // When pipeline.state == .idle and overlay is .idle, onCompleted shows and records the one-time notice.
        model.overlay.show(.idle)
        #expect(model.pipeline.state == .idle)
        model.pipeline.onCompleted?(completed)
        #expect(model.overlay.model.notice == "Add an OpenRouter key in Settings for AI cleanup")
        #expect(defaults.bool(forKey: "hasShownMissingCleanupKeyNotice"))
        await model.shutdown()
    }
}

@MainActor private final class IsolatedPermissionSystem: PermissionSystem {
    func accessibilityGranted() -> Bool { true }
    func inputMonitoringGranted() -> Bool { true }
    func requestAccessibility() {}
    func requestInputMonitoring() {}
    func open(_ url: URL) {}
    func relaunch(setupStep: OnboardingState.Step) {}
}

@MainActor private final class TestSetupPresenter: SetupWindowPresenting {
    var shows = 0
    var conditionalRestores = 0
    var permissionRestores = 0
    func show(model: AppModel) { shows += 1 }
    func restoreIfNeeded() { conditionalRestores += 1 }
    func restoreAfterPermission() { permissionRestores += 1 }
}

@MainActor private final class TestSetupWindowFocus: SetupWindowFocus {
    var isActive = false
    var hasOtherWindow = false
    var recoveries = 0
    var frontRegardless = 0
    func hasOtherVisibleWindow(than window: NSWindow) -> Bool { hasOtherWindow }
    func activateAndPresent(_ window: NSWindow) { window.orderOut(nil) }
    func recover(_ window: NSWindow) { recoveries += 1 }
    func orderFrontRegardless(_ window: NSWindow) { frontRegardless += 1 }
}

@MainActor private final class TestActivationPolicy: ActivationPolicySetting {
    var values: [Bool] = []
    func setRegular(_ regular: Bool) { values.append(regular) }
}
