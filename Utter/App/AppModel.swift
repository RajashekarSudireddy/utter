import AppKit
import Observation
import os
import SwiftUI

@MainActor @Observable final class AppModel {
    let settings = AppSettings()
    let onboarding: OnboardingState
    let permissions = PermissionManager()
    let apiKeyStore = APIKeyStore()
    let hotkey = HotkeyMonitor()
    let overlay = RecordingOverlay()
    let recorder = AudioRecorder()
    let appleSpeech = AppleSpeechTranscriptionEngine()
    let speechAssets: SpeechAssetSettings
    let transcription: SelectedTranscriptionEngine
    let personalData = PersonalDataStore()
    let pipeline: DictationPipeline
    let windowPolicy = WindowActivationCoordinator()
    private let setupPresenter: any SetupWindowPresenting
    private var activeObserver: NSObjectProtocol?
    private var aboutWindow: NSWindow?
    private var aboutCloseObserver: NSObjectProtocol?

    init(setupPresenter: (any SetupWindowPresenting)? = nil, initialOnboarding: OnboardingState? = nil) {
        self.onboarding = initialOnboarding ?? OnboardingState()
        self.setupPresenter = setupPresenter ?? SetupWindowPresenter(policy: windowPolicy)
        let session = URLSession.shared
        speechAssets = SpeechAssetSettings(provider: appleSpeech)
        transcription = SelectedTranscriptionEngine(settings: settings, apple: appleSpeech,
            cloud: ChunkedCloudTranscriptionEngine(settings: settings,
                transport: OpenRouterTranscriptionEngine(settings: settings, apiKeyStore: apiKeyStore, session: session)),
            hasCloudKey: { [apiKeyStore] in try !apiKeyStore.read().isEmpty })
        pipeline = DictationPipeline(recorder: recorder,
                                     transcription: transcription,
                                     cleanup: SelectedCleanupEngine(settings: settings.cleanup, apiKeyStore: apiKeyStore, session: session), inserter: TextInserter(),
                                     postprocess: { [personalData] in personalData.replace($0) },
                                     cleanupEnabled: { [settings] in settings.cleanup.engine != .off }) { [onboarding] in
            guard let app = NSWorkspace.shared.frontmostApplication,
                  (app.bundleIdentifier != Bundle.main.bundleIdentifier || (onboarding.step == .tryIt && NSApp.keyWindow?.title == "Utter Setup")) else { return nil }
            return .init(bundleID: app.bundleIdentifier, appName: app.localizedName ?? "App", processID: app.processIdentifier)
        }
        pipeline.onCompleted = { [weak self] completed in
            guard let self else { return }
            if completed.app.bundleID == Bundle.main.bundleIdentifier, onboarding.step == .tryIt { onboarding.didDictate = true }
            if let notice = settings.cleanup.takeMissingKeyNotice(for: completed.cleanupStatus) {
                overlay.showNotice(notice, duration: .seconds(6))
            }
            do { try personalData.record(completed) } catch { personalData.errorMessage = error.localizedDescription }
        }
        hotkey.preset = settings.hotkey
        hotkey.onAction = { [weak self] action in
            guard let self else { return }
            switch action {
            case .start:
                if permissions.ready {
                    pipeline.start(hints: personalData.hints)
                    overlay.model.locked = hotkey.isLocked
                }
                else { hotkey.reset(); showSetup(at: .permissions) }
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
        permissions.onMicrophoneRequestCompleted = { [weak self] in self?.setupPresenter.restoreAfterPermission() }
        activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.permissions.refresh()
                self?.setupPresenter.restoreIfNeeded()
            }
        }
        permissions.onRefresh = { [weak self] in
            guard let self else { return false }
            guard permissions.inputMonitoring else {
                hotkey.stop()
                if pipeline.state == .recording { pipeline.cancel() }
                return false
            }
            return hotkey.start()
        }
    }
    func start(arguments: [String] = ProcessInfo.processInfo.arguments) {
        do { try personalData.prune() } catch { personalData.errorMessage = error.localizedDescription }
        permissions.start()
        presentInitialSetup(arguments: arguments, permissionsReady: permissions.ready)
    }
    func presentInitialSetup(arguments: [String], permissionsReady: Bool) {
        if let step = OnboardingState.relaunchStep(arguments: arguments) { showSetup(at: step) }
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
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        if let aboutCloseObserver { NotificationCenter.default.removeObserver(aboutCloseObserver) }
        permissions.onMicrophoneRequestCompleted = nil
        permissions.onRefresh = nil
        permissions.stop()
        hotkey.stop()
        await pipeline.shutdown()
    }
}

@MainActor protocol SetupWindowPresenting: AnyObject {
    func show(model: AppModel)
    func restoreIfNeeded()
    func restoreAfterPermission()
}

@MainActor final class SetupWindowPresenter: NSObject, SetupWindowPresenting, NSWindowDelegate {
    private let logger = Logger(subsystem: "com.rajashekar.utter", category: "setup")
    private let focus: any SetupWindowFocus
    private let policy: WindowActivationCoordinator
    private var window: NSWindow?
    private var isOpen = false
    private var deactivateObserver: NSObjectProtocol?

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
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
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
    func recover(_ window: NSWindow)
    func orderFrontRegardless(_ window: NSWindow)
}

@MainActor private struct AppKitSetupWindowFocus: SetupWindowFocus {
    var isActive: Bool { NSApp.isActive }
    func hasOtherVisibleWindow(than window: NSWindow) -> Bool {
        NSApp.windows.contains { $0 !== window && $0.isVisible && $0.canBecomeKey }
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
