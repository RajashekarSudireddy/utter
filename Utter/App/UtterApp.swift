import SwiftUI

@main struct UtterApp: App {
    @NSApplicationDelegateAdaptor(UtterAppDelegate.self) private var delegate
    private var model: AppModel { delegate.model }
    var body: some Scene {
        MenuBarExtra("Utter", systemImage: model.pipeline.state == .recording ? "mic.fill" : "waveform") {
            Text(model.pipeline.state.label)
            if !model.pipeline.lastTranscript.isEmpty {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.pipeline.lastTranscript, forType: .string)
                } label: {
                    Text("Copy: " + String(model.pipeline.lastTranscript.prefix(80)))
                }
            }
            if model.pipeline.state != .idle { Button("Cancel Dictation") { model.pipeline.cancel() } }
            Divider()
            SettingsLink { Text("Settings…") }.keyboardShortcut(",")
            Button("Permissions…") { model.showPermissions() }
            Divider()
            Button("Quit Utter") { model.quit() }.keyboardShortcut("q")
        }
        Settings {
            SettingsView(settings: model.settings, keychain: model.keychain, onHotkeyChange: model.hotkeyChanged)
        }
    }
}

@MainActor final class UtterAppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var termination: Task<Void, Never>?
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Hosted unit tests load the app but must not start TCC/onboarding or global taps.
        guard NSClassFromString("XCTestCase") == nil,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        model.start()
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if termination == nil {
            termination = Task {
                await model.shutdown()
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }
}
