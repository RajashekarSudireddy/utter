import SwiftUI

@main struct UtterApp: App {
    @Environment(\.openWindow) private var openWindow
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
            Button("History…") {
                model.windowPolicy.open("history")
                openWindow(id: "history")
                NSApp.activate()
            }
            SettingsLink { Text("Settings…") }.keyboardShortcut(",")
            Button("Setup…") { model.showSetup() }
            Divider()
            Button("About Utter") { model.showAbout() }
            Button("Quit Utter") { model.quit() }.keyboardShortcut("q")
        }
        Window("Utter History", id: "history") {
            HistoryView(store: model.personalData)
                .onAppear { model.windowPolicy.open("history") }
                .onDisappear { model.windowPolicy.close("history") }
        }.defaultSize(width: 1100, height: 650)
            .defaultLaunchBehavior(.suppressed)
        Settings {
            SettingsView(settings: model.settings, apiKeyStore: model.apiKeyStore, speechAssets: model.speechAssets, onHotkeyChange: model.hotkeyChanged)
                .environment(model.personalData)
                .onAppear {
                    model.windowPolicy.open("settings")
                    NSApp.activate()
                }
                .onDisappear { model.windowPolicy.close("settings") }
        }
    }
}

@MainActor final class UtterAppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var termination: Task<Void, Never>?
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Hosted unit tests load the app but must not start TCC/onboarding or global taps.
        guard !AppModel.isRunningTests else { return }
        model.start()
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if termination == nil {
            let model = self.model
            termination = Self.runBoundedShutdown(
                timeout: .seconds(2),
                shutdown: { await model.shutdown() },
                reply: { sender.reply(toApplicationShouldTerminate: true) }
            )
        }
        return .terminateLater
    }

    @discardableResult
    static func runBoundedShutdown(
        timeout: Duration = .seconds(2),
        shutdown: @escaping @MainActor () async -> Void,
        reply: @escaping @MainActor () -> Void
    ) -> Task<Void, Never> {
        Task { @MainActor in
            var replied = false
            let watchdog = Task { @MainActor in
                do { try await Task.sleep(for: timeout) } catch { return }
                guard !replied else { return }
                replied = true
                reply()
            }
            await shutdown()
            watchdog.cancel()
            guard !replied else { return }
            replied = true
            reply()
        }
    }
}
