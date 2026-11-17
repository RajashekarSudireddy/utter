import AppKit
import Observation
import os
import SwiftData
import SwiftUI

@MainActor @Observable final class AppModel {
    nonisolated static var isRunningTests: Bool {
        NSClassFromString("XCTestCase") != nil
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    let settings: AppSettings
    let onboarding: OnboardingState
    let permissions: PermissionManager
    let apiKeyStore: APIKeyStore
    let hotkey = HotkeyMonitor()
    let overlay = RecordingOverlay()
    let recorder = AudioRecorder()
    let appleSpeech = AppleSpeechTranscriptionEngine()
    let speechAssets: SpeechAssetSettings
    let transcription: SelectedTranscriptionEngine
    let personalData: PersonalDataStore
    let pipeline: DictationPipeline
    let windowPolicy: WindowActivationCoordinator
    private let setupPresenter: any SetupWindowPresenting
    private let ephemeralDefaultsSuite: (defaults: UserDefaults, name: String)?
    private let ephemeralSupportDirectory: URL?
    private var activeObserver: NSObjectProtocol?
    private var aboutWindow: NSWindow?
    private var aboutCloseObserver: NSObjectProtocol?

    init(
        defaults: UserDefaults? = nil,
        applicationSupportDirectory: URL? = nil,
        settings: AppSettings? = nil,
        initialOnboarding: OnboardingState? = nil,
        permissions: PermissionManager? = nil,
        apiKeyStore: APIKeyStore? = nil,
        personalData: PersonalDataStore? = nil,
        windowPolicy: WindowActivationCoordinator? = nil,
        setupPresenter: (any SetupWindowPresenting)? = nil,
        startHotkeyTap: (() -> Bool)? = nil,
        isTesting: Bool = AppModel.isRunningTests
    ) {
        let resolvedDefaults: UserDefaults
        if let defaults {
            resolvedDefaults = defaults
            ephemeralDefaultsSuite = nil
        } else if isTesting {
            let suiteName = "com.rajashekar.utter.tests.\(UUID().uuidString)"
            let suite = UserDefaults(suiteName: suiteName) ?? UserDefaults()
            resolvedDefaults = suite
            ephemeralDefaultsSuite = (suite, suiteName)
        } else {
            resolvedDefaults = .standard
            ephemeralDefaultsSuite = nil
        }

        let resolvedSupportDirectory: URL
        if let applicationSupportDirectory {
            resolvedSupportDirectory = applicationSupportDirectory
            ephemeralSupportDirectory = nil
        } else if isTesting {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("utter-test-support-\(UUID().uuidString)", isDirectory: true)
            resolvedSupportDirectory = tempDir
            ephemeralSupportDirectory = tempDir
        } else {
            resolvedSupportDirectory = .applicationSupportDirectory
            ephemeralSupportDirectory = nil
        }

        let resolvedSettings = settings ?? AppSettings(
            defaults: resolvedDefaults,
            applicationSupportDirectory: resolvedSupportDirectory
        )
        self.settings = resolvedSettings
        self.onboarding = initialOnboarding ?? OnboardingState(defaults: resolvedDefaults)
        self.permissions = permissions ?? PermissionManager(defaults: resolvedDefaults)
        self.apiKeyStore = apiKeyStore ?? APIKeyStore(
            storage: FileAPIKeyStorage(applicationSupportDirectory: resolvedSupportDirectory)
        )

        if let personalData {
            self.personalData = personalData
        } else if isTesting {
            let container = try? ModelContainer(
                for: DictionaryEntry.self,
                DictationRecord.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
            self.personalData = PersonalDataStore(
                container: container,
                settings: HistorySettings(defaults: resolvedDefaults)
            )
        } else if applicationSupportDirectory != nil || defaults != nil {
            let container = try? ModelContainer(
                for: DictionaryEntry.self,
                DictationRecord.self,
                configurations: PersonalDataStore.persistentConfiguration(
                    applicationSupportDirectory: resolvedSupportDirectory
                )
            )
            self.personalData = PersonalDataStore(
                container: container,
                settings: HistorySettings(defaults: resolvedDefaults)
            )
        } else {
            self.personalData = PersonalDataStore()
        }

        let resolvedWindowPolicy = windowPolicy ?? WindowActivationCoordinator(
            policy: isTesting ? NoOpActivationPolicy() : nil
        )
        self.windowPolicy = resolvedWindowPolicy
        self.setupPresenter = setupPresenter ?? (
            isTesting ? NoOpSetupWindowPresenter() : SetupWindowPresenter(policy: resolvedWindowPolicy)
        )

        let session = URLSession.shared
        speechAssets = SpeechAssetSettings(provider: appleSpeech)
        let keyStore = self.apiKeyStore
        transcription = SelectedTranscriptionEngine(
            settings: resolvedSettings,
            apple: appleSpeech,
            cloud: ChunkedCloudTranscriptionEngine(
                settings: resolvedSettings,
                transport: OpenRouterTranscriptionEngine(settings: resolvedSettings, apiKeyStore: keyStore, session: session)
            ),
            hasCloudKey: { try !keyStore.read().isEmpty }
        )
        let store = self.personalData
        let onboardingState = self.onboarding
        pipeline = DictationPipeline(
            recorder: recorder,
            transcription: transcription,
            cleanup: SelectedCleanupEngine(settings: resolvedSettings.cleanup, apiKeyStore: keyStore, session: session),
            inserter: TextInserter(),
            postprocess: { store.replace($0) },
            cleanupEnabled: { resolvedSettings.cleanup.engine != .off },
            tonePreset: { context in
                TonePreset.resolve(bundleID: context.bundleID, overrides: resolvedSettings.cleanup.toneOverrides)
            }
        ) {
            guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
            if app.bundleIdentifier == Bundle.main.bundleIdentifier {
                guard onboardingState.step == .tryIt,
                      let window = NSApp.keyWindow,
                      window.title == "Utter Setup",
                      window.firstResponder is NSText else { return nil }
            }
            return .init(bundleID: app.bundleIdentifier, appName: app.localizedName ?? "App", processID: app.processIdentifier)
        }
        pipeline.onCompleted = { [weak self] completed in
            guard let self else { return }
            if completed.app.bundleID == Bundle.main.bundleIdentifier, onboarding.step == .tryIt { onboarding.didDictate = true }
            if self.pipeline.state == .idle,
               let notice = self.settings.cleanup.takeMissingKeyNotice(for: completed.cleanupStatus) {
                overlay.showNotice(notice, duration: .seconds(6))
            }
            do { try self.personalData.record(completed) } catch { self.personalData.errorMessage = error.localizedDescription }
        }
        hotkey.preset = resolvedSettings.hotkey
        hotkey.canStart = { [weak self] in self?.pipeline.canStart ?? true }
        hotkey.canCancel = { [weak self] in self?.pipeline.hasCancelableWork ?? false }
        hotkey.isRecordingState = { [weak self] in self?.pipeline.state == .recording }
        hotkey.onAction = { [weak self] action in
            guard let self else { return }
            switch action {
            case .start:
                guard pipeline.canStart else { hotkey.reset(); return }
                if self.permissions.ready {
                    pipeline.start(hints: self.personalData.hints)
                    if pipeline.state == .recording { overlay.model.locked = hotkey.isLocked }
                } else {
                    hotkey.reset()
                    showSetup(at: .permissions)
                }
            case .stop: pipeline.stop()
            case .cancel: pipeline.cancel()
            }
        }
        pipeline.onStateChange = { [weak self] state in
            guard let self else { return }
            overlay.show(state)
            if state != .recording { hotkey.reset() }
        }
        pipeline.onCleanupFallback = { [weak self] in self?.overlay.showNotice($0) }
        transcription.onNotice = { [weak self] in self?.overlay.model.transcriptionNotice = $0 }
        overlay.model.dismiss = { [weak self] in self?.pipeline.dismissError() }
        recorder.onLevel = { [weak self] in self?.overlay.model.level = $0 }
        recorder.onInterruption = { [weak self] in self?.pipeline.handleRecorderInterruption() }
        self.permissions.onMicrophoneRequestCompleted = { [weak self] in self?.setupPresenter.restoreAfterPermission() }
        activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.permissions.refresh()
                self?.setupPresenter.restoreIfNeeded()
            }
        }
        let activateHotkey = startHotkeyTap ?? (isTesting ? { false } : { [hotkey] in hotkey.start() })
        self.permissions.onRefresh = { [weak self] in
            guard let self else { return false }
            guard self.permissions.inputMonitoring else {
                hotkey.stop()
                if pipeline.state == .recording { pipeline.cancel() }
                return false
            }
            return activateHotkey()
        }
    }
    func start() {
        do { try personalData.prune() } catch { personalData.errorMessage = error.localizedDescription }
        permissions.start()
        presentInitialSetup(permissionsReady: permissions.ready)
    }
    func presentInitialSetup(permissionsReady: Bool) {
        if let step = onboarding.consumeRelaunchStep() { showSetup(at: step) }
        else if !onboarding.hasCompletedOnboarding { showSetup() }
        else if !permissionsReady { showSetup(at: .permissions) }
    }
    func hotkeyChanged() { pipeline.cancel(); hotkey.preset = settings.hotkey }
    func showSetup(at step: OnboardingState.Step? = nil) {
        onboarding.reopen(at: step, permissionsReady: permissions.ready)
        setupPresenter.show(model: self)
    }
    func showAbout() {
        if aboutWindow == nil {
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 420, height: 360),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "About Utter"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AboutView())
            window.center(); aboutWindow = window
            aboutCloseObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.windowPolicy.close("about") }
            }
        }
        windowPolicy.open("about")
        NSApp.activate()
        aboutWindow?.makeKeyAndOrderFront(nil)
    }
    func quit() { NSApp.terminate(nil) }
    func shutdown() async {
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
            self.activeObserver = nil
        }
        if let aboutCloseObserver {
            NotificationCenter.default.removeObserver(aboutCloseObserver)
            self.aboutCloseObserver = nil
        }
        permissions.onMicrophoneRequestCompleted = nil
        permissions.onRefresh = nil
        permissions.stop()
        hotkey.stop()
        await pipeline.shutdown()
        if let ephemeralDefaultsSuite {
            ephemeralDefaultsSuite.defaults.removePersistentDomain(forName: ephemeralDefaultsSuite.name)
        }
        if let ephemeralSupportDirectory {
            try? FileManager.default.removeItem(at: ephemeralSupportDirectory)
        }
    }
}

@MainActor protocol SetupWindowPresenting: AnyObject {
    func show(model: AppModel)
    func restoreIfNeeded()
    func restoreAfterPermission()
}

@MainActor final class NoOpSetupWindowPresenter: SetupWindowPresenting {
    func show(model: AppModel) {}
    func restoreIfNeeded() {}
    func restoreAfterPermission() {}
}

@MainActor final class SetupWindowPresenter: NSObject, SetupWindowPresenting, NSWindowDelegate {
    private let logger = Logger(subsystem: "com.rajashekar.utter", category: "setup")
    private let focus: any SetupWindowFocus
    private let policy: WindowActivationCoordinator
    private var window: NSWindow?
    private var isOpen = false
    nonisolated(unsafe) private var deactivateObserver: NSObjectProtocol?

    init(policy: WindowActivationCoordinator, focus: (any SetupWindowFocus)? = nil) {
        self.policy = policy
        self.focus = focus ?? AppKitSetupWindowFocus()
        super.init()
        deactivateObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.logger.notice("Application deactivated while Setup is open: \(self?.isOpen ?? false)") }
        }
    }
    func show(model: AppModel) {
        if window == nil {
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 580, height: 640),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Utter Setup"
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.collectionBehavior.insert(.moveToActiveSpace)
            window.delegate = self
            window.contentView = NSHostingView(rootView: SetupView(model: model, close: { [weak window] in window?.close() }))
            window.center()
            self.window = window
        }
        isOpen = true
        policy.open("setup")
        logger.notice("Showing Setup")
        if let window { focus.activateAndPresent(window) }
        logger.notice("Setup presented; visible: \(self.window?.isVisible ?? false), active: \(self.focus.isActive)")
    }
    func restoreIfNeeded() {
        guard let window else { return }
        Self.recoverIfNeeded(window: window, isOpen: isOpen, focus: focus)
    }
    func restoreAfterPermission() {
        guard let window else { return }
        logger.notice("Microphone request completed; Setup open: \(self.isOpen), visible: \(window.isVisible), active: \(self.focus.isActive)")
        guard isOpen, !window.isVisible else { return }
        logger.notice("Restoring ordered-out Setup without activating")
        focus.orderFrontRegardless(window)
    }
    static func recoverIfNeeded(window: NSWindow, isOpen: Bool, focus: any SetupWindowFocus) {
        guard isOpen, focus.isActive, !window.isVisible, !focus.hasOtherVisibleWindow(than: window) else { return }
        focus.recover(window)
    }
    func windowWillClose(_ notification: Notification) {
        isOpen = false
        policy.close("setup")
        logger.notice("Setup closed")
    }
    deinit {
        if let deactivateObserver { NotificationCenter.default.removeObserver(deactivateObserver) }
    }
}

@MainActor protocol SetupWindowFocus {
    var isActive: Bool { get }
    func hasOtherVisibleWindow(than window: NSWindow) -> Bool
    func activateAndPresent(_ window: NSWindow)
    func recover(_ window: NSWindow)
    func orderFrontRegardless(_ window: NSWindow)
}

extension SetupWindowFocus {
    func activateAndPresent(_ window: NSWindow) {
        guard !AppModel.isRunningTests else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

@MainActor private struct AppKitSetupWindowFocus: SetupWindowFocus {
    var isActive: Bool { NSApp.isActive }
    func hasOtherVisibleWindow(than window: NSWindow) -> Bool {
        NSApp.windows.contains { $0 !== window && $0.isVisible && $0.canBecomeKey }
    }
    func activateAndPresent(_ window: NSWindow) {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
    func recover(_ window: NSWindow) { window.makeKeyAndOrderFront(nil) }
    func orderFrontRegardless(_ window: NSWindow) { window.orderFrontRegardless() }
}

@MainActor protocol ActivationPolicySetting {
    func setRegular(_ regular: Bool)
}

@MainActor private struct AppKitActivationPolicy: ActivationPolicySetting {
    func setRegular(_ regular: Bool) { NSApp.setActivationPolicy(regular ? .regular : .accessory) }
}

@MainActor private struct NoOpActivationPolicy: ActivationPolicySetting {
    func setRegular(_ regular: Bool) {}
}

@MainActor final class WindowActivationCoordinator {
    private let policy: any ActivationPolicySetting
    private var openWindows: Set<String> = []

    init(policy: (any ActivationPolicySetting)? = nil) { self.policy = policy ?? AppKitActivationPolicy() }
    func open(_ window: String) {
        let wasEmpty = openWindows.isEmpty
        openWindows.insert(window)
        if wasEmpty && !openWindows.isEmpty { policy.setRegular(true) }
    }
    func close(_ window: String) {
        guard openWindows.remove(window) != nil, openWindows.isEmpty else { return }
        policy.setRegular(false)
    }
}
