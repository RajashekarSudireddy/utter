import AppKit
import Foundation
import Testing
@testable import Utter

@MainActor struct OnboardingTests {
    @Test func dockReopenPreservesOpenSectionAndSetup() throws {
        let name = "utter-dock-open-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let onboarding = OnboardingState(defaults: defaults)
        onboarding.complete()
        let presenter = TestSetupPresenter()
        let model = AppModel(setupPresenter: presenter, initialOnboarding: onboarding)
        model.show(.dictionary)
        model.reopenMainWindow()
        #expect(model.sidebarItem == .dictionary && !model.showingSetup && presenter.shows == 2)
        model.showSetup(at: .transcription)
        onboarding.didDictate = true
        model.reopenMainWindow()
        #expect(model.showingSetup && onboarding.step == .transcription && onboarding.didDictate)
    }

    @Test func dockReopenWithoutWindowUsesOnboardingAndPendingRelaunch() throws {
        let name = "utter-dock-closed-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let onboarding = OnboardingState(defaults: defaults)
        onboarding.next()
        let presenter = TestSetupPresenter()
        let model = AppModel(setupPresenter: presenter, initialOnboarding: onboarding)
        model.reopenMainWindow()
        #expect(model.showingSetup && onboarding.step == .permissions)
        model.finishSetup()
        presenter.isOpen = false
        model.sidebarItem = .history
        model.reopenMainWindow()
        #expect(!model.showingSetup && model.sidebarItem == .history)
        presenter.isOpen = false
        OnboardingState.saveRelaunchStep(.key, defaults: defaults)
        model.reopenMainWindow()
        #expect(model.showingSetup && onboarding.step == .key)
        #expect(onboarding.consumeRelaunchStep() == nil)
    }

    @Test func navigationAndSetupCompletion() throws {
        let name = "utter-navigation-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let presenter = TestSetupPresenter()
        let model = AppModel(setupPresenter: presenter, initialOnboarding: OnboardingState(defaults: defaults))
        model.show(.history)
        #expect(model.showingSetup)
        model.finishSetup()
        #expect(!model.showingSetup && model.sidebarItem == .home)
        #expect(model.lastSettingsSection == .general)
        #expect(SidebarItem(section: .settings) == .settings(.general))
        for section in MainSection.allCases {
            model.show(section)
            #expect(model.sidebarItem == SidebarItem(section: section, settings: model.lastSettingsSection) && !model.showingSetup)
        }
        for page in SettingsSection.allCases {
            model.show(.settings, settings: page)
            #expect(model.sidebarItem == .settings(page))
        }
        model.show(.settings)
        #expect(model.sidebarItem == .settings(.key))
        presenter.isOpen = false
        model.reopenMainWindow()
        #expect(model.sidebarItem == .settings(.key))
        for page in SettingsSection.allCases {
            #expect(SidebarItem.settings(page).title == "Settings — \(page.rawValue)")
        }
        model.showSetup(at: .permissions)
        #expect(model.showingSetup && model.onboarding.step == .permissions)
    }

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

    @Test func launchAlwaysShowsHomeOrSetup() throws {
        let name = "utter-launch-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let onboarding = OnboardingState(defaults: defaults)
        onboarding.next()
        let presenter = TestSetupPresenter()
        let model = AppModel(setupPresenter: presenter, initialOnboarding: onboarding)
        model.presentInitialWindow(permissionsReady: true)
        #expect(presenter.shows == 1 && model.showingSetup && onboarding.step == .permissions)
        model.finishSetup()
        model.sidebarItem = .history
        model.presentInitialWindow(permissionsReady: true)
        #expect(presenter.shows == 2 && !model.showingSetup && model.sidebarItem == .home)
        model.presentInitialWindow(permissionsReady: false)
        #expect(presenter.shows == 3 && model.showingSetup && onboarding.step == .permissions)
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
        let model = AppModel(setupPresenter: presenter, initialOnboarding: restored)
        model.presentInitialWindow(permissionsReady: true)
        #expect(presenter.shows == 1)
        #expect(restored.step == .permissions)
        model.presentInitialWindow(permissionsReady: true)
        #expect(presenter.shows == 2 && model.sidebarItem == .home && !model.showingSetup)
        #expect(restored.consumeRelaunchStep() == nil)
        await model.shutdown()
    }

    @Test func permissionRefreshDoesNotPresentOrReplaceSetup() {
        let presenter = TestSetupPresenter()
        let model = AppModel(setupPresenter: presenter)
        model.showSetup()
        #expect(presenter.shows == 1)
        model.permissions.refresh()
        #expect(presenter.shows == 1)
        #expect(presenter.conditionalRestores == 0)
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

    @Test func permissionRecoveryDoesNotActivateInactiveApp() {
        let policy = WindowActivationCoordinator(policy: TestActivationPolicy())
        let focus = TestSetupWindowFocus()
        let presenter = SetupWindowPresenter(policy: policy, focus: focus)
        let model = AppModel(setupPresenter: presenter)
        presenter.show(model: model)
        // Simulate the OS ordering out the still-open window after a prompt.
        NSApp.windows.first { $0.title == "Utter" }?.orderOut(nil)
        presenter.restoreAfterPermission()
        #expect(focus.frontRegardless == 1)
        #expect(focus.recoveries == 0)
        NSApp.windows.first { $0.title == "Utter" }?.close()
    }

    @Test func activationWaitsUntilAfterRegularPolicy() {
        let policy = TestActivationPolicy()
        let focus = TestSetupWindowFocus()
        let presenter = SetupWindowPresenter(policy: WindowActivationCoordinator(policy: policy), focus: focus)
        let model = AppModel(setupPresenter: presenter)
        presenter.show(model: model)
        #expect(policy.values == [true])
        #expect(focus.activations == 0 && focus.scheduled != nil)
        focus.scheduled?()
        #expect(focus.activations == 1)
        NSApp.windows.first { $0.identifier?.rawValue == "UtterMainWindow" }?.close()
    }

    @Test func homeRelaunchIntentIsConsumedOnce() throws {
        let name = "utter-home-relaunch-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let onboarding = OnboardingState(defaults: defaults)
        onboarding.complete()
        OnboardingState.saveRelaunchHome(defaults: defaults)
        let presenter = TestSetupPresenter()
        let model = AppModel(setupPresenter: presenter, initialOnboarding: onboarding)
        model.presentInitialWindow(permissionsReady: false)
        #expect(presenter.shows == 1 && model.sidebarItem == .home && !model.showingSetup)
        #expect(onboarding.consumeRelaunchDestination() == nil)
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
}

@MainActor private final class TestSetupPresenter: SetupWindowPresenting {
    var shows = 0
    var isOpen = false
    var conditionalRestores = 0
    var permissionRestores = 0
    func show(model: AppModel) { shows += 1; isOpen = true }
    func suspend() { isOpen = false }
    func restoreIfNeeded() { conditionalRestores += 1 }
    func restoreAfterPermission() { permissionRestores += 1 }
}

@MainActor private final class TestSetupWindowFocus: SetupWindowFocus {
    var isActive = false
    var hasOtherWindow = false
    var recoveries = 0
    var frontRegardless = 0
    var scheduled: (@MainActor () -> Void)?
    var activations = 0
    func schedule(_ action: @escaping @MainActor () -> Void) { scheduled = action }
    func activateAndShow(_ window: NSWindow) { activations += 1 }
    func hasOtherVisibleWindow(than window: NSWindow) -> Bool { hasOtherWindow }
    func recover(_ window: NSWindow) { recoveries += 1 }
    func orderFrontRegardless(_ window: NSWindow) { frontRegardless += 1 }
}

@MainActor private final class TestActivationPolicy: ActivationPolicySetting {
    var values: [Bool] = []
    func setRegular(_ regular: Bool) { values.append(regular) }
}
