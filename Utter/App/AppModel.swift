import AppKit
import Observation
import SwiftUI

@MainActor @Observable final class AppModel {
    let settings = AppSettings()
    let onboarding = OnboardingState()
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
    private var setupWindow: NSWindow?
    private var aboutWindow: NSWindow?

    init() {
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
            if settings.cleanup.engine == .openRouter, (try? apiKeyStore.read().isEmpty) == true,
               let notice = settings.cleanup.takeMissingKeyNotice() { overlay.showNotice(notice, duration: .seconds(6)) }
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
        if !onboarding.hasCompletedOnboarding { showSetup() }
        else if !permissions.ready { showSetup(at: .permissions) }
    }
    func hotkeyChanged() { pipeline.cancel(); hotkey.preset = settings.hotkey }
    func showSetup(at step: OnboardingState.Step = .welcome) {
        onboarding.reopen(at: step)
        if setupWindow == nil {
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 580, height: 640),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Utter Setup"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SetupView(model: self, close: { [weak window] in window?.close() }))
            window.center(); setupWindow = window
        }
        NSApp.activate()
        setupWindow?.makeKeyAndOrderFront(nil)
    }
    func showAbout() {
        if aboutWindow == nil {
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 420, height: 360),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "About Utter"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AboutView())
            window.center(); aboutWindow = window
        }
        NSApp.activate()
        aboutWindow?.makeKeyAndOrderFront(nil)
    }
    func quit() { NSApp.terminate(nil) }
    func shutdown() async {
        permissions.onRefresh = nil
        permissions.stop()
        hotkey.stop()
        await pipeline.shutdown()
    }
}
