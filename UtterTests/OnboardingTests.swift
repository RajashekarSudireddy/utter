import AppKit
import Foundation
import Testing
@testable import Utter

@MainActor struct OnboardingTests {
    @Test func completionPersistsOnlyWhenFinishedAndRelaunchFlagIsSingleShot() throws {
        let name = "utter-onboarding-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(3, forKey: "onboardingStep")

        let state = OnboardingState(defaults: defaults)
        #expect(!state.hasCompletedOnboarding)
        #expect(!state.didDictate)
        #expect(!state.consumeRelaunchFlag())

        OnboardingState.saveRelaunchFlag(defaults: defaults)
        #expect(state.consumeRelaunchFlag())
        #expect(!state.consumeRelaunchFlag())

        state.didDictate = true
        state.complete()
        #expect(state.hasCompletedOnboarding)
        #expect(defaults.object(forKey: "onboardingStep") == nil)
        #expect(OnboardingState(defaults: defaults).hasCompletedOnboarding)
    }

    @Test func firstLaunchMissingPermissionsCompletedQuietAndRelaunchOpenUnifiedSettingsAppropriately() async throws {
        let name = "utter-launch-flow-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        // 1. First launch opens unified Settings even when permissions are already ready.
        let firstRunPresenter = TestSettingsPresenter()
        let firstRunOnboarding = OnboardingState(defaults: defaults)
        let firstRunModel = AppModel(
            defaults: defaults,
            initialOnboarding: firstRunOnboarding,
            settingsPresenter: firstRunPresenter
        )
        firstRunModel.presentInitialSettings(permissionsReady: true)
        #expect(firstRunPresenter.shows == 1)
        #expect(!firstRunModel.focusPermissionsOnSession)
        #expect(firstRunModel.permissionsFocusRequestID == 0)

        // Closing Settings marks onboarding complete so subsequent ready launches stay quiet.
        firstRunPresenter.simulateClose(model: firstRunModel)
        #expect(firstRunOnboarding.hasCompletedOnboarding)
        await firstRunModel.shutdown()

        // 2. Completed onboarding + ready permissions does NOT open Settings on launch.
        let quietPresenter = TestSettingsPresenter()
        let completedOnboarding = OnboardingState(defaults: defaults)
        #expect(completedOnboarding.hasCompletedOnboarding)
        let quietModel = AppModel(
            defaults: defaults,
            initialOnboarding: completedOnboarding,
            settingsPresenter: quietPresenter
        )
        quietModel.presentInitialSettings(permissionsReady: true)
        #expect(quietPresenter.shows == 0)
        await quietModel.shutdown()

        // 3. Completed onboarding + missing permissions opens Settings focused on Permissions.
        let missingPermsPresenter = TestSettingsPresenter()
        let missingPermsModel = AppModel(
            defaults: defaults,
            initialOnboarding: OnboardingState(defaults: defaults),
            settingsPresenter: missingPermsPresenter
        )
        missingPermsModel.presentInitialSettings(permissionsReady: false)
        #expect(missingPermsPresenter.shows == 1)
        #expect(missingPermsModel.focusPermissionsOnSession)
        #expect(missingPermsModel.permissionsFocusRequestID == 1)
        await missingPermsModel.shutdown()

        // 4. Relaunch flag reopens Settings once even when onboarding is complete and permissions are ready.
        OnboardingState.saveRelaunchFlag(defaults: defaults)
        let relaunchPresenter = TestSettingsPresenter()
        let relaunchModel = AppModel(
            defaults: defaults,
            initialOnboarding: OnboardingState(defaults: defaults),
            settingsPresenter: relaunchPresenter
        )
        relaunchModel.presentInitialSettings(permissionsReady: true)
        #expect(relaunchPresenter.shows == 1)
        #expect(relaunchModel.focusPermissionsOnSession)
        #expect(relaunchModel.permissionsFocusRequestID == 1)

        // Single-shot: calling presentInitialSettings again does not reopen.
        relaunchModel.presentInitialSettings(permissionsReady: true)
        #expect(relaunchPresenter.shows == 1)
        await relaunchModel.shutdown()
    }

    @Test func hotkeyWithoutPermissionsResetsAndFocusesPermissionsInSettings() async {
        let presenter = TestSettingsPresenter()
        let model = AppModel(settingsPresenter: presenter)
        #expect(!model.permissions.ready)

        model.hotkey.onAction?(.start)
        #expect(presenter.shows == 1)
        #expect(model.focusPermissionsOnSession)
        #expect(model.permissionsFocusRequestID == 1)

        // Pressing hotkey again while Settings is already open scrolls/focuses Permissions again without starting session over.
        let sessionBefore = model.settingsSessionID
        model.hotkey.onAction?(.start)
        #expect(presenter.shows == 2)
        #expect(model.settingsSessionID == sessionBefore)
        #expect(model.permissionsFocusRequestID == 2)
        await model.shutdown()
    }

    @Test func closingSettingsCommitsKeyDraftAndSkipsPrematureCompletionDuringRelaunchOrShutdown() async throws {
        let name = "utter-close-commit-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let system = IsolatedPermissionSystem()
        system.deferRelaunch = true
        let permissions = PermissionManager(system: system, defaults: defaults)
        let keyStorage = FakeAPIKeyStorage()
        keyStorage.key = ""
        let keyStore = APIKeyStore(storage: keyStorage)
        let presenter = TestSettingsPresenter()
        let model = AppModel(
            defaults: defaults,
            permissions: permissions,
            apiKeyStore: keyStore,
            settingsPresenter: presenter
        )

        // During an in-progress relaunch, closing Settings must NOT prematurely mark onboarding complete.
        model.showSettings()
        model.openRouterKeyDraft = "  sk-or-v1-auto\nkey "
        permissions.relaunchReopeningSettings()
        #expect(permissions.isRelaunching)
        presenter.simulateClose(model: model)
        #expect(!model.onboarding.hasCompletedOnboarding)
        #expect(try keyStore.read() == "sk-or-v1-autokey")
        #expect(model.openRouterKeyDraft.isEmpty)

        // Abort relaunch so user closes Settings normally -> onboarding completes.
        system.pendingCompletion?(false)
        #expect(!permissions.isRelaunching)
        model.showSettings()
        presenter.simulateClose(model: model)
        #expect(model.onboarding.hasCompletedOnboarding)
        await model.shutdown()

        // During app shutdown, closing Settings does not mark a fresh onboarding complete.
        let shutdownName = "utter-shutdown-close-\(UUID())"
        let shutdownDefaults = try #require(UserDefaults(suiteName: shutdownName))
        defer { shutdownDefaults.removePersistentDomain(forName: shutdownName) }
        let shutdownPresenter = TestSettingsPresenter()
        let shutdownModel = AppModel(defaults: shutdownDefaults, settingsPresenter: shutdownPresenter)
        await shutdownModel.shutdown()
        shutdownPresenter.simulateClose(model: shutdownModel)
        #expect(!shutdownModel.onboarding.hasCompletedOnboarding)
    }

    @Test func dictationInsideSettingsWorksOnlyWhenTryDictationIsFocused() async throws {
        let selfBundleID = Bundle.main.bundleIdentifier
        let utterApp = DictationContext(bundleID: selfBundleID, appName: "Utter", processID: ProcessInfo.processInfo.processIdentifier)
        let externalApp = DictationContext(bundleID: "com.apple.TextEdit", appName: "TextEdit", processID: 777)

        var activeSnapshot = ActiveAppSnapshot(
            app: utterApp,
            keyWindowTitle: AppModel.settingsWindowTitle,
            hasTextResponder: true
        )
        let recorder = MockSettingsRecorder()
        let transcription = MockSettingsTranscription()
        let cleanup = MockSettingsCleanup()
        let inserter = MockSettingsInserter()
        let presenter = TestSettingsPresenter()
        let model = AppModel(
            settingsPresenter: presenter,
            audioRecorder: recorder,
            transcriptionEngine: transcription,
            cleanupEngine: cleanup,
            inserter: inserter,
            activeAppProvider: { activeSnapshot }
        )

        // 1. API key / Model ID / other text field focused inside Utter Settings (isTryDictationFocused == false) -> REJECTED!
        #expect(!model.isTryDictationFocused)
        model.pipeline.start()
        #expect(recorder.starts == 0)
        #expect(model.pipeline.state == .error("Focus an app with a text field before dictating."))
        model.pipeline.dismissError()

        // 2. Try Dictation focused, but another Utter window (e.g. Utter History) is key -> REJECTED!
        model.isTryDictationFocused = true
        activeSnapshot = ActiveAppSnapshot(app: utterApp, keyWindowTitle: "Utter History", hasTextResponder: true)
        model.pipeline.start()
        #expect(recorder.starts == 0)
        #expect(model.pipeline.state == .error("Focus an app with a text field before dictating."))
        model.pipeline.dismissError()

        // 3. Try Dictation focused, Utter Settings key, but no text responder -> REJECTED!
        activeSnapshot = ActiveAppSnapshot(app: utterApp, keyWindowTitle: AppModel.settingsWindowTitle, hasTextResponder: false)
        model.pipeline.start()
        #expect(recorder.starts == 0)
        model.pipeline.dismissError()

        // 4. External app works even when isTryDictationFocused == false.
        model.isTryDictationFocused = false
        activeSnapshot = ActiveAppSnapshot(app: externalApp, keyWindowTitle: nil, hasTextResponder: false)
        #expect(model.resolveDictationTarget(snapshot: activeSnapshot)?.bundleID == "com.apple.TextEdit")

        // 5. Try Dictation focused in Utter Settings -> starts recording, and losing focus mid-recording cancels!
        activeSnapshot = ActiveAppSnapshot(app: utterApp, keyWindowTitle: AppModel.settingsWindowTitle, hasTextResponder: true)
        model.isTryDictationFocused = true
        model.pipeline.start()
        #expect(recorder.starts == 1)
        #expect(model.pipeline.state == .recording)

        // Simulating user clicking into the API key field mid-recording cancels immediately.
        model.isTryDictationFocused = false
        #expect(model.pipeline.state == .idle)
        #expect(recorder.cancels == 1)
        #expect(!model.onboarding.didDictate)

        // 6. Full practice dictation into Try Dictation completes, pastes, and marks didDictate + hasCompletedOnboarding!
        model.isTryDictationFocused = true
        model.pipeline.start()
        #expect(model.pipeline.state == .recording)
        model.pipeline.stop()
        for _ in 0..<200 where !model.onboarding.didDictate {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(inserter.inserted == ["Hello from Try Dictation"])
        #expect(model.onboarding.didDictate)
        #expect(model.onboarding.hasCompletedOnboarding)
        await model.shutdown()
    }

    @Test func permissionsSummaryAndAutoExpandHandleMissingRelaunchAndReadyStates() {
        let allMissing = SettingsView.permissionsSummary(microphone: false, accessibility: false, inputMonitoring: false, tapAvailable: false)
        #expect(!allMissing.isReady)
        #expect(allMissing.title == "Action required (3 missing)")
        #expect(allMissing.symbol == "exclamationmark.triangle.fill")

        let oneMissing = SettingsView.permissionsSummary(microphone: true, accessibility: false, inputMonitoring: true, tapAvailable: false)
        #expect(!oneMissing.isReady)
        #expect(oneMissing.title == "Action required (1 missing)")

        let needsRelaunch = SettingsView.permissionsSummary(microphone: true, accessibility: true, inputMonitoring: true, tapAvailable: false)
        #expect(!needsRelaunch.isReady)
        #expect(needsRelaunch.title == "Action required (reopen Utter)")

        let ready = SettingsView.permissionsSummary(microphone: true, accessibility: true, inputMonitoring: true, tapAvailable: true)
        #expect(ready.isReady)
        #expect(ready.title == "All permissions granted")
        #expect(ready.symbol == "checkmark.circle.fill")

        #expect(SettingsView.shouldAutoExpandPermissions(permissionsReady: false, hasCompletedOnboarding: true, focusPermissions: false))
        #expect(SettingsView.shouldAutoExpandPermissions(permissionsReady: true, hasCompletedOnboarding: false, focusPermissions: false))
        #expect(SettingsView.shouldAutoExpandPermissions(permissionsReady: true, hasCompletedOnboarding: true, focusPermissions: true))
        #expect(!SettingsView.shouldAutoExpandPermissions(permissionsReady: true, hasCompletedOnboarding: true, focusPermissions: false))
    }

    @Test func permissionRefreshDoesNotPresentOrReplaceSettings() async {
        let presenter = TestSettingsPresenter()
        let model = AppModel(settingsPresenter: presenter)
        model.showSettings()
        #expect(presenter.shows == 1)
        model.permissions.refresh()
        #expect(presenter.shows == 1)
        #expect(presenter.conditionalRestores == 0)
        await model.shutdown()
    }

    @Test func activationUsesConditionalRecovery() async {
        let presenter = TestSettingsPresenter()
        let model = AppModel(settingsPresenter: presenter)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(presenter.conditionalRestores == 1)
        await model.shutdown()
    }

    @Test func microphoneCompletionUsesConditionalRecovery() async {
        let presenter = TestSettingsPresenter()
        let model = AppModel(settingsPresenter: presenter)
        model.permissions.onMicrophoneRequestCompleted?()
        #expect(presenter.permissionRestores == 1)
        await model.shutdown()
    }

    @Test func settingsRecoveryRespectsApplicationAndWindowFocus() {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 100, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let focus = TestSettingsWindowFocus()
        SettingsWindowPresenter.recoverIfNeeded(window: window, isOpen: true, focus: focus)
        #expect(focus.recoveries == 0)
        focus.isActive = true
        focus.hasOtherWindow = true
        SettingsWindowPresenter.recoverIfNeeded(window: window, isOpen: true, focus: focus)
        #expect(focus.recoveries == 0)
        focus.hasOtherWindow = false
        SettingsWindowPresenter.recoverIfNeeded(window: window, isOpen: false, focus: focus)
        #expect(focus.recoveries == 0)
        SettingsWindowPresenter.recoverIfNeeded(window: window, isOpen: true, focus: focus)
        #expect(focus.recoveries == 1)
    }

    @Test func permissionRecoveryDoesNotActivateInactiveApp() async {
        let policy = WindowActivationCoordinator(policy: TestActivationPolicy())
        let focus = TestSettingsWindowFocus()
        let presenter = SettingsWindowPresenter(policy: policy, focus: focus)
        let model = AppModel(settingsPresenter: presenter)
        presenter.show(model: model)
        // Simulate the OS ordering out the still-open window after a prompt.
        NSApp.windows.first { $0.title == AppModel.settingsWindowTitle }?.orderOut(nil)
        presenter.restoreAfterPermission()
        #expect(focus.frontRegardless == 1)
        #expect(focus.recoveries == 0)
        NSApp.windows.first { $0.title == AppModel.settingsWindowTitle }?.close()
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

        // Default test AppModel uses NoOpSettingsWindowPresenter and does not install a live global event tap.
        model.showSettings()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible || $0.title != AppModel.settingsWindowTitle })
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
        coordinator.open("settings")
        coordinator.open("history")
        coordinator.open("settings")
        coordinator.close("settings")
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
    var deferRelaunch = false
    var pendingCompletion: (@MainActor (Bool) -> Void)?
    func accessibilityGranted() -> Bool { true }
    func inputMonitoringGranted() -> Bool { true }
    func requestAccessibility() {}
    func requestInputMonitoring() {}
    func open(_ url: URL) {}
    func relaunch() {}
    func relaunch(completion: @escaping @MainActor (Bool) -> Void) {
        if deferRelaunch {
            pendingCompletion = completion
        } else {
            completion(true)
        }
    }
}

@MainActor private final class MockSettingsRecorder: AudioRecording {
    var onBuffer: AudioBufferHandler?
    var starts = 0
    var stops = 0
    var cancels = 0
    func start() throws { starts += 1 }
    func stop() throws -> URL {
        stops += 1
        return URL(fileURLWithPath: "/tmp/utter-try-dictation-\(UUID()).wav")
    }
    func cancel() { cancels += 1 }
}

@MainActor private final class MockSettingsTranscription: TranscriptionEngine {
    func transcribe(audioURL: URL, hints: [String]?) async throws -> String {
        "Hello from Try Dictation"
    }
}

@MainActor private final class MockSettingsCleanup: CleanupEngine {
    func clean(_ rawText: String, context: DictationContext) async throws -> String { rawText }
}

@MainActor private final class MockSettingsInserter: TextInserting {
    var inserted: [String] = []
    func insert(_ text: String, into app: DictationContext, onPaste: () -> Void) async throws {
        inserted.append(text)
        onPaste()
    }
}

@MainActor private final class TestSettingsPresenter: SettingsWindowPresenting {
    private(set) var isOpen = false
    var shows = 0
    var conditionalRestores = 0
    var permissionRestores = 0
    func show(model: AppModel) {
        isOpen = true
        shows += 1
    }
    func simulateClose(model: AppModel) {
        isOpen = false
        model.handleSettingsWindowWillClose()
    }
    func restoreIfNeeded() { conditionalRestores += 1 }
    func restoreAfterPermission() { permissionRestores += 1 }
}

@MainActor private final class TestSettingsWindowFocus: SettingsWindowFocus {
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
