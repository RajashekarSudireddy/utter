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
            Button("Open Utter") { model.show(.home) }.keyboardShortcut("o")
            Button("History…") { model.show(.history) }
            Button("Settings…") { model.show(.settings) }.keyboardShortcut(",")
            Button("Setup…") { model.showSetup() }
            Divider()
            Button("About Utter") { model.showAbout() }
            Button("Quit Utter") { model.quit() }.keyboardShortcut("q")
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { model.show(.settings) }.keyboardShortcut(",")
            }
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
        #if DEBUG
        if CommandLine.arguments.contains("--utter-debug-relaunch") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.model.permissions.relaunch(setupStep: .permissions)
            }
        }
        #endif
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        model.reopenMainWindow()
        return true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.isRelaunching {
            model.prepareForRelaunch()
            if model.relaunchShutdownComplete { return .terminateNow }
        }
        if termination == nil {
            termination = Task {
                await model.shutdown()
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }
}
