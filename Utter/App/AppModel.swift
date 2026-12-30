import AppKit
import Observation
import os
import SwiftData
import SwiftUI

struct ActiveAppSnapshot: Sendable {
    let app: DictationContext?
    let keyWindowTitle: String?
    let hasTextResponder: Bool
}

@MainActor private final class DictationTargetBox {
    var resolve: () -> DictationContext? = { nil }
}

@MainActor @Observable final class AppModel {
    nonisolated static let settingsWindowTitle = "Utter Settings"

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
    let recorder: AudioRecorder
    let appleSpeech = AppleSpeechTranscriptionEngine()
    let speechAssets: SpeechAssetSettings
    let transcription: SelectedTranscriptionEngine
    let personalData: PersonalDataStore
    let pipeline: DictationPipeline
    let windowPolicy: WindowActivationCoordinator

    var isTryDictationFocused = false {
        didSet {
            if oldValue, !isTryDictationFocused {
                cancelSelfTargetedDictationIfNeeded()
            }
        }
    }
    var openRouterKeyDraft = ""
    private(set) var settingsSessionID = 0
    private(set) var focusPermissionsOnSession = false
    private(set) var permissionsFocusRequestID = 0
    var isSettingsOpen: Bool { settingsPresenter.isOpen }

    private let settingsPresenter: any SettingsWindowPresenting
    private let activeAppProvider: () -> ActiveAppSnapshot
    private let ephemeralDefaultsSuite: (defaults: UserDefaults, name: String)?
    private let ephemeralSupportDirectory: URL?
    private let networkSession: URLSession?
    private var activeObserver: NSObjectProtocol?
    private var aboutWindow: NSWindow?
    private var aboutCloseObserver: NSObjectProtocol?
    private var isShuttingDown = false

    init(
        defaults: UserDefaults? = nil,
        applicationSupportDirectory: URL? = nil,
        settings: AppSettings? = nil,
        initialOnboarding: OnboardingState? = nil,
        permissions: PermissionManager? = nil,
        apiKeyStore: APIKeyStore? = nil,
        personalData: PersonalDataStore? = nil,
        windowPolicy: WindowActivationCoordinator? = nil,
        settingsPresenter: (any SettingsWindowPresenting)? = nil,
        audioRecorder: (any AudioRecording)? = nil,
        transcriptionEngine: TranscriptionEngine? = nil,
        cleanupEngine: CleanupEngine? = nil,
        inserter: TextInserting? = nil,
        activeAppProvider: (() -> ActiveAppSnapshot)? = nil,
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
        let resolvedRecorder = AudioRecorder()
        self.recorder = resolvedRecorder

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
        self.settingsPresenter = settingsPresenter ?? (
            isTesting ? NoOpSettingsWindowPresenter() : SettingsWindowPresenter(policy: resolvedWindowPolicy)
        )
        self.activeAppProvider = activeAppProvider ?? Self.systemActiveAppSnapshot

        let dedicatedSession: URLSession? = isTesting ? nil : OpenRouterNetwork.makeSession()
        self.networkSession = dedicatedSession
        let session = dedicatedSession ?? URLSession.shared
        speechAssets = SpeechAssetSettings(provider: appleSpeech)
        let keyStore = self.apiKeyStore
        let defaultTranscription = SelectedTranscriptionEngine(
            settings: resolvedSettings,
            apple: appleSpeech,
            cloud: ChunkedCloudTranscriptionEngine(
                settings: resolvedSettings,
                transport: OpenRouterTranscriptionEngine(settings: resolvedSettings, apiKeyStore: keyStore, session: session)
            ),
            hasCloudKey: { try !keyStore.read().isEmpty }
        )
        self.transcription = defaultTranscription
        resolvedRecorder.shouldRecordToFile = { [weak resolvedSettings, weak keyStore] in
            guard let resolvedSettings else { return true }
            if resolvedSettings.sttEngine == .openRouter { return true }
            return resolvedSettings.cloudFallbackEnabled && ((try? keyStore?.read().isEmpty) == false)
        }
        resolvedRecorder.preferredLiveFormat = { [weak defaultTranscription] in
            defaultTranscription?.preferredLiveAudioFormat
        }
        let store = self.personalData
        let targetBox = DictationTargetBox()
        pipeline = DictationPipeline(
            recorder: audioRecorder ?? resolvedRecorder,
            transcription: transcriptionEngine ?? defaultTranscription,
            cleanup: cleanupEngine ?? SelectedCleanupEngine(settings: resolvedSettings.cleanup, apiKeyStore: keyStore, session: session),
            inserter: inserter ?? TextInserter(),
            postprocess: { store.replace($0) },
            cleanupEnabled: { resolvedSettings.cleanup.engine != .off },
            tonePreset: { context in
                TonePreset.resolve(bundleID: context.bundleID, overrides: resolvedSettings.cleanup.toneOverrides)
            }
        ) {
            targetBox.resolve()
        }
        targetBox.resolve = { [weak self] in
            guard let self else { return nil }
            return self.resolveDictationTarget(snapshot: self.activeAppProvider())
        }
        pipeline.onCompleted = { [weak self] completed in
            guard let self else { return }
            if completed.app.bundleID == Bundle.main.bundleIdentifier {
                self.onboarding.didDictate = true
                self.onboarding.complete()
            }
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
                    showSettings(focusPermissions: true)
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
        defaultTranscription.onNotice = { [weak self] in self?.overlay.model.transcriptionNotice = $0 }
        overlay.model.dismiss = { [weak self] in self?.pipeline.dismissError() }
        resolvedRecorder.onLevel = { [weak self] in self?.overlay.model.level = $0 }
        resolvedRecorder.onInterruption = { [weak self] in self?.pipeline.handleRecorderInterruption() }
        self.permissions.onMicrophoneRequestCompleted = { [weak self] in self?.settingsPresenter.restoreAfterPermission() }
        activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.permissions.refresh()
                self?.settingsPresenter.restoreIfNeeded()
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

    private static func systemActiveAppSnapshot() -> ActiveAppSnapshot {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let app = frontmost.map {
            DictationContext(
                bundleID: $0.bundleIdentifier,
                appName: $0.localizedName ?? "App",
                processID: $0.processIdentifier
            )
        }
        // Only inspect NSApp key window / responder when Utter itself is frontmost.
        guard let app, app.bundleID == Bundle.main.bundleIdentifier else {
            return ActiveAppSnapshot(app: app, keyWindowTitle: nil, hasTextResponder: false)
        }
        let keyWindow = NSApp.keyWindow
        let responder = keyWindow?.firstResponder
        let isSecureField = responder is NSSecureTextField
            || (responder as? NSTextView)?.delegate is NSSecureTextField
        return ActiveAppSnapshot(
            app: app,
            keyWindowTitle: keyWindow?.title,
            hasTextResponder: (responder is NSText) && !isSecureField
        )
    }

    func resolveDictationTarget(snapshot: ActiveAppSnapshot) -> DictationContext? {
        guard let app = snapshot.app else { return nil }
        if app.bundleID == Bundle.main.bundleIdentifier {
            guard isTryDictationFocused,
                  snapshot.keyWindowTitle == Self.settingsWindowTitle,
                  snapshot.hasTextResponder else { return nil }
        }
        return app
    }

    func cancelSelfTargetedDictationIfNeeded() {
        guard pipeline.hasCancelableWork,
              pipeline.activeTargetBundleID == Bundle.main.bundleIdentifier else { return }
        pipeline.cancel()
    }

    func handleSettingsWindowDidResignKey() {
        cancelSelfTargetedDictationIfNeeded()
    }

    func handleSettingsWindowWillClose() {
        isTryDictationFocused = false
        if pipeline.hasCancelableWork,
           (pipeline.activeTargetBundleID == Bundle.main.bundleIdentifier || pipeline.state == .recording) {
            pipeline.cancel()
        }
        try? OpenRouterKeyView.commitKeyDraft(&openRouterKeyDraft, to: apiKeyStore)
        if !isShuttingDown && !permissions.isRelaunching {
            onboarding.complete()
        }
    }

    func start() {
        isShuttingDown = false
        do { try personalData.prune() } catch { personalData.errorMessage = error.localizedDescription }
        permissions.start()
        presentInitialSettings(permissionsReady: permissions.ready)
        // Proactively prewarm purely local on-device Apple speech after launch so the first dictation is hot.
        if permissions.ready, settings.sttEngine == .onDevice {
            appleSpeech.prewarm(language: settings.sttLanguage)
        }
    }

    func presentInitialSettings(permissionsReady: Bool) {
        if onboarding.consumeRelaunchFlag() {
            showSettings(focusPermissions: true)
        } else if !onboarding.hasCompletedOnboarding {
            showSettings(focusPermissions: false)
        } else if !permissionsReady {
            showSettings(focusPermissions: true)
        }
    }

    func hotkeyChanged() { pipeline.cancel(); hotkey.preset = settings.hotkey }

    func showSettings(focusPermissions: Bool = false) {
        if !settingsPresenter.isOpen {
            settingsSessionID += 1
            focusPermissionsOnSession = focusPermissions
        }
        if focusPermissions {
            permissionsFocusRequestID += 1
        }
        settingsPresenter.show(model: self)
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
        isShuttingDown = true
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
        networkSession?.invalidateAndCancel()
        if let ephemeralDefaultsSuite {
            ephemeralDefaultsSuite.defaults.removePersistentDomain(forName: ephemeralDefaultsSuite.name)
        }
        if let ephemeralSupportDirectory {
            try? FileManager.default.removeItem(at: ephemeralSupportDirectory)
        }
    }
}

@MainActor protocol SettingsWindowPresenting: AnyObject {
    var isOpen: Bool { get }
    func show(model: AppModel)
    func restoreIfNeeded()
    func restoreAfterPermission()
}

@MainActor final class NoOpSettingsWindowPresenter: SettingsWindowPresenting {
    private(set) var isOpen = false
    func show(model: AppModel) { isOpen = true }
    func restoreIfNeeded() {}
    func restoreAfterPermission() {}
}

@MainActor final class SettingsWindowPresenter: NSObject, SettingsWindowPresenting, NSWindowDelegate {
    private let logger = Logger(subsystem: "com.rajashekar.utter", category: "settings")
    private let focus: any SettingsWindowFocus
    private let policy: WindowActivationCoordinator
    private weak var presentedModel: AppModel?
    private var window: NSWindow?
    private(set) var isOpen = false
    nonisolated(unsafe) private var deactivateObserver: NSObjectProtocol?

    init(policy: WindowActivationCoordinator, focus: (any SettingsWindowFocus)? = nil) {
        self.policy = policy
        self.focus = focus ?? AppKitSettingsWindowFocus()
        super.init()
        deactivateObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.logger.notice("Application deactivated while Settings is open: \(self?.isOpen ?? false)") }
        }
    }

    func show(model: AppModel) {
        presentedModel = model
        if window == nil {
            let window = NSWindow(
                contentRect: .init(x: 0, y: 0, width: 580, height: 680),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = AppModel.settingsWindowTitle
            window.contentMinSize = NSSize(width: 540, height: 480)
            window.setContentSize(NSSize(width: 580, height: 680))
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.collectionBehavior.insert(.moveToActiveSpace)
            window.delegate = self
            window.contentView = NSHostingView(
                rootView: SettingsView(model: model).environment(model.personalData)
            )
            window.center()
            self.window = window
        }
        isOpen = true
        policy.open("settings")
        logger.notice("Showing Settings")
        if let window { focus.activateAndPresent(window) }
        logger.notice("Settings presented; visible: \(self.window?.isVisible ?? false), active: \(self.focus.isActive)")
    }

    func restoreIfNeeded() {
        guard let window else { return }
        Self.recoverIfNeeded(window: window, isOpen: isOpen, focus: focus)
    }

    func restoreAfterPermission() {
        guard let window else { return }
        logger.notice("Microphone request completed; Settings open: \(self.isOpen), visible: \(window.isVisible), active: \(self.focus.isActive)")
        guard isOpen, !window.isVisible else { return }
        logger.notice("Restoring ordered-out Settings without activating")
        focus.orderFrontRegardless(window)
    }

    static func recoverIfNeeded(window: NSWindow, isOpen: Bool, focus: any SettingsWindowFocus) {
        guard isOpen, focus.isActive, !window.isVisible, !focus.hasOtherVisibleWindow(than: window) else { return }
        focus.recover(window)
    }

    func windowDidResignKey(_ notification: Notification) {
        presentedModel?.handleSettingsWindowDidResignKey()
    }

    func windowWillClose(_ notification: Notification) {
        isOpen = false
        presentedModel?.handleSettingsWindowWillClose()
        policy.close("settings")
        logger.notice("Settings closed")
    }

    deinit {
        if let deactivateObserver { NotificationCenter.default.removeObserver(deactivateObserver) }
    }
}

@MainActor protocol SettingsWindowFocus {
    var isActive: Bool { get }
    func hasOtherVisibleWindow(than window: NSWindow) -> Bool
    func activateAndPresent(_ window: NSWindow)
    func recover(_ window: NSWindow)
    func orderFrontRegardless(_ window: NSWindow)
}

extension SettingsWindowFocus {
    func activateAndPresent(_ window: NSWindow) {
        guard !AppModel.isRunningTests else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

@MainActor private struct AppKitSettingsWindowFocus: SettingsWindowFocus {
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
