import SwiftUI
import ServiceManagement

struct SettingsView: View {
    @Bindable var settings: AppSettings
    let apiKeyStore: APIKeyStore
    let speechAssets: SpeechAssetSettings
    var onHotkeyChange: () -> Void
    var catalog: any STTModelCatalog = OpenRouterSTTModelCatalog()
    @State private var key = ""
    @State private var keyMessage = ""
    @State private var message = ""
    @State private var models: [STTModel] = []
    @State private var loading = false
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            Section("OpenRouter") {
                SecureField("API key", text: $key, prompt: Text("Enter your OpenRouter API key"))
                    .textContentType(.password)
                HStack {
                    Button("Save Key") { saveKey() }.disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Remove Key") {
                        do { try apiKeyStore.save(""); key = ""; keyMessage = "API key removed." }
                        catch { keyMessage = error.localizedDescription }
                    }
                }
                if !keyMessage.isEmpty {
                    Text(keyMessage).font(.callout).accessibilityAddTraits(.updatesFrequently)
                }
                Text("Stored in a private file on this Mac. Used for cloud transcription, fallback, and optional cloud cleanup.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Transcription") {
                Picker("STT engine", selection: $settings.sttEngine) {
                    ForEach(TranscriptionSelection.allCases) { Text($0.title).tag($0) }
                }
                if settings.sttEngine == .openRouter {
                    Toggle("Transcribe while speaking (cloud)", isOn: $settings.cloudLiveTranscription)
                    Text("Uploads speech chunks to OpenRouter during recording. If a chunk fails, retries the full recording after you stop. Turn off to upload only after release.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Picker("Language", selection: $settings.sttLanguage) {
                    Text("Auto").tag("")
                    ForEach(Self.languages, id: \.code) { Text($0.name).tag($0.code) }
                    if !settings.sttLanguage.isEmpty, !Self.languages.contains(where: { $0.code == settings.sttLanguage }) {
                        Text(settings.sttLanguage).tag(settings.sttLanguage)
                    }
                }.disabled(speechAssets.downloading)
                if settings.sttEngine == .onDevice {
                    Text("Transcribes live on this Mac. Auto uses the Mac’s language; choose a language for other speech. Uses OpenRouter if Apple speech is unavailable.")
                        .font(.caption).foregroundStyle(.secondary)
                    switch speechAssets.availability {
                    case .ready(let locale):
                        Label("Ready · \(Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier)", systemImage: "checkmark.circle")
                            .font(.callout)
                    case .needsDownload:
                        Text("Download Apple speech assets to enable live transcription. Until then, recordings use OpenRouter.")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("Download Speech Assets") {
                            Task { await speechAssets.download(language: settings.sttLanguage) }
                        }.disabled(speechAssets.downloading)
                    case .unavailable(let reason):
                        Text(reason + " Using OpenRouter.").font(.caption).foregroundStyle(.secondary)
                    }
                    if speechAssets.downloading {
                        if let progress = speechAssets.progress { ProgressView(progress).accessibilityLabel("Speech asset download") }
                        else { ProgressView("Preparing speech download…").controlSize(.small) }
                    }
                    if let error = speechAssets.errorMessage {
                        Text("Download failed: \(error) Try Download Speech Assets again.")
                            .font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
                Picker("Transcription model", selection: $settings.sttModel) {
                    Section("Recommended for dictation") {
                        ForEach(OpenRouterSTTModelCatalog.recommendedIDs, id: \.self) { id in
                            Text(models.first(where: { $0.id == id })?.name ?? id).tag(id)
                        }
                    }
                    if !OpenRouterSTTModelCatalog.recommendedIDs.contains(settings.sttModel), !models.contains(where: { $0.id == settings.sttModel }) {
                        Text(modelLabel(selectedModel)).tag(settings.sttModel)
                    }
                    Section("All models") {
                        ForEach(models.filter { !OpenRouterSTTModelCatalog.recommendedIDs.contains($0.id) }) {
                            Text(modelLabel($0)).tag($0.id)
                        }
                    }
                }
                .help("Used by OpenRouter cloud transcription and Apple speech fallback.")
                if catalog.isSlow(selectedModel) {
                    Text("Slow, not recommended for dictation. Choose a recommended model for faster cloud transcription.")
                        .font(.caption).foregroundStyle(.orange)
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
        .task(id: settings.sttLanguage) { await speechAssets.refresh(language: settings.sttLanguage) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await speechAssets.refresh(language: settings.sttLanguage) }
        }
        .task {
            do { keyMessage = try apiKeyStore.read().isEmpty ? "Enter your OpenRouter API key." : "API key saved." }
            catch { keyMessage = error.localizedDescription }
            await loadModels()
        }
    }
    private func saveKey() {
        do { try apiKeyStore.save(key); key = ""; keyMessage = "API key saved." }
        catch { keyMessage = error.localizedDescription }
    }
    private func loadModels() async {
        loading = true
        defer { loading = false }
        do { models = try await catalog.models() }
        catch { message = "Could not refresh models: \(error.localizedDescription) Your selected model is still available." }
    }
    private var selectedModel: STTModel {
        models.first(where: { $0.id == settings.sttModel }) ?? STTModel(id: settings.sttModel, name: settings.sttModel)
    }
    private func modelLabel(_ model: STTModel) -> String {
        catalog.isSlow(model) ? "\(model.name) — slow, not recommended for dictation" : model.name
    }
    private static let languages: [(code: String, name: String)] = Locale.LanguageCode.isoLanguageCodes
        .filter { $0.identifier.count == 2 }
        .compactMap { code in
            Locale.current.localizedString(forLanguageCode: code.identifier).map { (code.identifier, $0.capitalized) }
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
}
