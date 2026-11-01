import AppKit
import Observation
import os
import SwiftUI

struct RelaunchGate {
    enum Decision { case relaunchNow, deferUntilSafe, manualOnly }
    let pipelineIdle: Bool
    let downloading: Bool
    let setupStep: OnboardingState.Step?
    let hasUnsavedInput: Bool

    var decision: Decision {
        guard setupStep == .permissions, !hasUnsavedInput else { return .manualOnly }
        guard pipelineIdle, !downloading else { return .deferUntilSafe }
        return .relaunchNow
    }
}

@MainActor @Observable final class AppModel {
    let settings = AppSettings()
    let onboarding: OnboardingState
    let permissions: PermissionManager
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
    private let relaunchUI: any RelaunchUI
    private(set) var isRelaunching = false
    private(set) var relaunchShutdownComplete = false
    private var restoreWindowAfterRelaunchFailure = false
    private var activeObserver: NSObjectProtocol?
    var sidebarItem: SidebarItem = .home {
        didSet {
            if case .settings(let page) = sidebarItem { lastSettingsSection = page }
        }
    }
    private(set) var lastSettingsSection: SettingsSection = .general
    private(set) var lastDictation: DictationCompleted?
    var showingSetup = false

    init(setupPresenter: (any SetupWindowPresenting)? = nil, initialOnboarding: OnboardingState? = nil,
         permissionManager: PermissionManager? = nil, relaunchUI: (any RelaunchUI)? = nil) {
        self.permissions = permissionManager ?? PermissionManager()
        self.relaunchUI = relaunchUI ?? AppKitRelaunchUI()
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
                                     cleanupEnabled: { [settings] in settings.cleanup.engine != .off }) {
            guard let app = NSWorkspace.shared.frontmostApplication,
                  (app.bundleIdentifier != Bundle.main.bundleIdentifier || NSApp.keyWindow?.identifier?.rawValue == "UtterMainWindow") else { return nil }
            return .init(bundleID: app.bundleIdentifier, appName: app.localizedName ?? "App", processID: app.processIdentifier)
        }
        pipeline.onCompleted = { [weak self] completed in
            guard let self else { return }
            lastDictation = completed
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
        permissions.canAutoRelaunch = { [weak self] in
            guard let self else { return false }
            guard self.setupPresenter.isOpen else { return false }
            // Automatic recovery is limited to the permissions step, which has no editable input.
            return RelaunchGate(pipelineIdle: self.pipeline.state == .idle, downloading: self.speechAssets.downloading,
                                setupStep: self.showingSetup ? self.onboarding.step : nil,
                                hasUnsavedInput: false).decision == .relaunchNow
        }
        permissions.onAutoRelaunch = { [weak self] in
            guard let self else { return }
            if self.showingSetup { self.permissions.relaunch(setupStep: self.onboarding.step) }
            else { self.permissions.relaunchHome() }
        }
        permissions.onWillRelaunch = { [weak self] in self?.prepareForRelaunch() }
        permissions.onRelaunchOpened = { [weak self] in
            guard let self else { return }
            Task {
                await self.shutdown()
                self.relaunchShutdownComplete = true
                self.relaunchUI.terminate()
            }
        }
        permissions.onRelaunchFailed = { [weak self] in self?.recoverFromFailedRelaunch() }
        permissions.onMicrophoneRequestCompleted = { [weak self] in self?.setupPresenter.restoreAfterPermission() }
        activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isRelaunching else { return }
                self.permissions.refresh()
                self.setupPresenter.restoreIfNeeded()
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
    func start() {
        do { try personalData.prune() } catch { personalData.errorMessage = error.localizedDescription }
        permissions.start()
        presentInitialWindow(permissionsReady: permissions.ready)
    }
    func presentInitialWindow(permissionsReady: Bool) {
        if let destination = onboarding.consumeRelaunchDestination() {
            switch destination {
            case .setup(let step): showSetup(at: step)
            case .home: show(.home)
            }
        } else if !onboarding.hasCompletedOnboarding { showSetup() }
        else if !permissionsReady { showSetup(at: .permissions) }
        else { show(.home) }
    }
    func reopenMainWindow() {
        guard !isRelaunching else { return }
        if setupPresenter.isOpen {
            setupPresenter.show(model: self)
        } else if let destination = onboarding.consumeRelaunchDestination() {
            switch destination {
            case .setup(let step): showSetup(at: step)
            case .home: show(.home)
            }
        } else if !onboarding.hasCompletedOnboarding {
            showSetup()
        } else {
            showingSetup = false
            setupPresenter.show(model: self)
        }
    }
    func hotkeyChanged() { pipeline.cancel(); hotkey.preset = settings.hotkey }
    func showSetup(at step: OnboardingState.Step? = nil) {
        guard !isRelaunching else { return }
        onboarding.reopen(at: step, permissionsReady: permissions.ready)
        showingSetup = true
        setupPresenter.show(model: self)
    }
    func show(_ section: MainSection, settings: SettingsSection? = nil) {
        guard !isRelaunching else { return }
        if !onboarding.hasCompletedOnboarding { showSetup(); return }
        showingSetup = false
        sidebarItem = SidebarItem(section: section, settings: settings ?? lastSettingsSection)
        setupPresenter.show(model: self)
    }
    func finishSetup() { onboarding.complete(); showingSetup = false; sidebarItem = .home }
    func showAbout() { show(.about) }
    func prepareForRelaunch() {
        guard !isRelaunching else { return }
        isRelaunching = true
        restoreWindowAfterRelaunchFailure = setupPresenter.isOpen
        permissions.stop()
        hotkey.stop()
        setupPresenter.suspend()
        overlay.suspend()
        relaunchUI.hideWindows()
    }
    private func recoverFromFailedRelaunch() {
        isRelaunching = false
        overlay.resume()
        if restoreWindowAfterRelaunchFailure { setupPresenter.show(model: self) }
        permissions.start()
    }
    func quitForManualReopen() {
        onboarding.saveRelaunchDestination(showingSetup ? .setup(onboarding.step) : .home)
        quit()
    }
    func quit() { relaunchUI.terminate() }
    func shutdown() async {
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        permissions.onWillRelaunch = nil
        permissions.onRelaunchOpened = nil
        permissions.onRelaunchFailed = nil
        permissions.canAutoRelaunch = nil
        permissions.onAutoRelaunch = nil
        permissions.onMicrophoneRequestCompleted = nil
        permissions.onRefresh = nil
        permissions.stop()
        hotkey.stop()
        await pipeline.shutdown()
    }
}

@MainActor protocol RelaunchUI {
    func hideWindows()
    func terminate()
}

@MainActor private struct AppKitRelaunchUI: RelaunchUI {
    func hideWindows() {
        NSApp.windows.forEach { $0.orderOut(nil) }
        NSApp.setActivationPolicy(.accessory)
    }
    func terminate() { NSApp.terminate(nil) }
}

@MainActor protocol SetupWindowPresenting: AnyObject {
    var isOpen: Bool { get }
    func show(model: AppModel)
    func suspend()
    func restoreIfNeeded()
    func restoreAfterPermission()
}

@MainActor final class SetupWindowPresenter: NSObject, SetupWindowPresenting, NSWindowDelegate {
    private let logger = Logger(subsystem: "com.rajashekar.utter", category: "setup")
    private let focus: any SetupWindowFocus
    private let policy: WindowActivationCoordinator
    private var window: NSWindow?
    private(set) var isOpen = false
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
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1000, height: 680),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = "Utter"
            window.identifier = NSUserInterfaceItemIdentifier("UtterMainWindow")
            window.minSize = NSSize(width: 900, height: 600)
            if !window.setFrameUsingName("UtterMainWindow") { window.center() }
            window.setFrameAutosaveName("UtterMainWindow")
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.collectionBehavior.insert(.moveToActiveSpace)
            window.delegate = self
            window.contentView = NSHostingView(rootView: MainWindowView(model: model))
            self.window = window
        }
        isOpen = true
        policy.open("main")
        logger.notice("Showing Setup")
        focus.schedule { [weak self] in
            guard let self, self.isOpen, let window = self.window else { return }
            self.focus.activateAndShow(window)
        }
        logger.notice("Setup presented; visible: \(self.window?.isVisible ?? false), active: \(self.focus.isActive)")
    }
    func suspend() {
        isOpen = false
        policy.close("main")
        window?.orderOut(nil)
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
        policy.close("main")
        logger.notice("Setup closed")
    }
    deinit {
        if let deactivateObserver { NotificationCenter.default.removeObserver(deactivateObserver) }
    }
}

@MainActor protocol SetupWindowFocus {
    var isActive: Bool { get }
    func schedule(_ action: @escaping @MainActor () -> Void)
    func activateAndShow(_ window: NSWindow)
    func hasOtherVisibleWindow(than window: NSWindow) -> Bool
    func recover(_ window: NSWindow)
    func orderFrontRegardless(_ window: NSWindow)
}

@MainActor private struct AppKitSetupWindowFocus: SetupWindowFocus {
    var isActive: Bool { NSApp.isActive }
    func schedule(_ action: @escaping @MainActor () -> Void) { DispatchQueue.main.async { action() } }
    func activateAndShow(_ window: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if !NSApp.isActive { window.orderFrontRegardless() }
    }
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
