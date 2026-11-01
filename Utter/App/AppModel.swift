import AppKit
import Observation
import SwiftUI

@MainActor @Observable final class AppModel {
    let settings = AppSettings()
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
    private var permissionWindow: NSWindow?

    init() {
        let session = URLSession.shared
        speechAssets = SpeechAssetSettings(provider: appleSpeech)
        transcription = SelectedTranscriptionEngine(settings: settings, apple: appleSpeech,
            cloud: ChunkedCloudTranscriptionEngine(settings: settings,
                transport: OpenRouterTranscriptionEngine(settings: settings, apiKeyStore: apiKeyStore, session: session)))
        pipeline = DictationPipeline(recorder: recorder,
                                     transcription: transcription,
                                     cleanup: SelectedCleanupEngine(settings: settings.cleanup, apiKeyStore: apiKeyStore, session: session), inserter: TextInserter(),
                                     postprocess: { [personalData] in personalData.replace($0) },
                                     cleanupEnabled: { [settings] in settings.cleanup.engine != .off }) {
            guard let app = NSWorkspace.shared.frontmostApplication,
                  app.bundleIdentifier != Bundle.main.bundleIdentifier else { return nil }
            return .init(bundleID: app.bundleIdentifier, appName: app.localizedName ?? "App", processID: app.processIdentifier)
        }
        pipeline.onCompleted = { [weak self] completed in
            guard let self else { return }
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
                else { hotkey.reset(); showPermissions() }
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
        if !permissions.ready { showPermissions() }
    }
    func hotkeyChanged() { pipeline.cancel(); hotkey.preset = settings.hotkey }
    func showPermissions() {
        if permissionWindow == nil {
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 520, height: 580),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Utter Permissions"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: PermissionsView(permissions: permissions))
            window.center(); permissionWindow = window
        }
        NSApp.activate()
        permissionWindow?.makeKeyAndOrderFront(nil)
    }
    func quit() { NSApp.terminate(nil) }
    func shutdown() async {
        permissions.onRefresh = nil
        permissions.stop()
        hotkey.stop()
        await pipeline.shutdown()
    }
}
