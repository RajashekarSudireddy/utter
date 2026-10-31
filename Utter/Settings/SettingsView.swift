import SwiftUI
import ServiceManagement

struct SettingsView: View {
    @Bindable var settings: AppSettings
    let keychain: KeychainStore
    var onHotkeyChange: () -> Void
    @State private var key = ""
    @State private var message = ""
    @State private var models: [STTModel] = []
    @State private var loading = false
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            Section("OpenRouter") {
                SecureField("API key", text: $key, prompt: Text("Enter a key to save or replace"))
                    .textContentType(.password)
                HStack {
                    Button("Save Key") { saveKey() }.disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Remove Key") {
                        do { try keychain.save(""); key = ""; message = "API key removed." }
                        catch { message = error.localizedDescription }
                    }
                }
                Text("Stored in your login Keychain. Recordings are sent to OpenRouter for transcription.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Transcription model", selection: $settings.sttModel) {
                    if !models.contains(where: { $0.id == settings.sttModel }) {
                        Text(settings.sttModel).tag(settings.sttModel)
                    }
                    ForEach(models) { Text($0.name).tag($0.id) }
                }
                HStack {
                    Button("Refresh Models") { Task { await loadModels() } }.disabled(loading)
                    if loading { ProgressView().controlSize(.small) }
                }
            }
            CleanupSettingsView(settings: settings.cleanup)
            Section("Dictation") {
                Picker("Hotkey", selection: $settings.hotkey) {
                    ForEach(HotkeyPreset.allCases) { Text($0.title).tag($0) }
                }
                .onChange(of: settings.hotkey) { onHotkeyChange() }
                Text("Hold for 150 ms to talk; release to paste. Double-tap to lock recording, then tap once to stop. Esc cancels. Recordings stop at 10 minutes.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("For Fn, set “Press 🌐 key to” to “Do Nothing” in System Settings → Keyboard. Modifier shortcuts may also affect the focused app.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            PersonalDataSettingsView()
            Section("General") {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in
                        do {
                            if enabled { try SMAppService.mainApp.register() }
                            else { try SMAppService.mainApp.unregister() }
                            if SMAppService.mainApp.status == .requiresApproval {
                                message = "Approve Utter in System Settings → General → Login Items & Extensions."
                            }
                        } catch { message = error.localizedDescription; launchAtLogin = SMAppService.mainApp.status == .enabled }
                    }
            }
            if !message.isEmpty { Text(message).font(.callout).textSelection(.enabled).accessibilityAddTraits(.updatesFrequently) }
        }
        .formStyle(.grouped).padding(12).frame(width: 550, height: 590)
        .onAppear { NSApp.activate() }
        .task {
            do { message = try keychain.read().isEmpty ? "No API key saved." : "API key is saved in Keychain." }
            catch { message = error.localizedDescription }
            await loadModels()
        }
    }
    private func saveKey() {
        do { try keychain.save(key); key = ""; message = "API key saved in Keychain." }
        catch { message = error.localizedDescription }
    }
    private func loadModels() async {
        loading = true
        defer { loading = false }
        do { models = try await OpenRouterTranscriptionEngine.models() }
        catch { message = "Could not refresh models: \(error.localizedDescription) Your selected model is still available." }
    }
}
