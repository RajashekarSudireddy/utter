import SwiftUI
import ServiceManagement

struct LaunchAtLoginGuard: Sendable {
    private(set) var isReverting = false

    mutating func handleChange(
        enabled: Bool,
        register: () throws -> Void,
        unregister: () throws -> Void,
        currentStatus: () -> SMAppService.Status
    ) -> (revertedValue: Bool?, message: String?) {
        if isReverting {
            isReverting = false
            return (nil, nil)
        }
        do {
            if enabled { try register() }
            else { try unregister() }
            if currentStatus() == .requiresApproval {
                return (nil, "Approve Utter in System Settings → General → Login Items & Extensions.")
            }
            return (nil, "")
        } catch {
            let actual = currentStatus() == .enabled
            if actual != enabled {
                isReverting = true
                return (actual, error.localizedDescription)
            }
            return (nil, error.localizedDescription)
        }
    }
}

struct SettingsView: View {
    @Bindable var settings: AppSettings
    let apiKeyStore: APIKeyStore
    let speechAssets: SpeechAssetSettings
    var onHotkeyChange: () -> Void
    var catalog: any STTModelCatalog = OpenRouterSTTModelCatalog()
    @State private var message = ""
    @State private var models: [STTModel] = []
    @State private var loading = false
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var launchAtLoginGuard = LaunchAtLoginGuard()

    var body: some View {
        Form {
            Section("OpenRouter") {
                OpenRouterKeyView(store: apiKeyStore)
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
                    SpeechAssetsView(assets: speechAssets, language: settings.sttLanguage)
                    Toggle("Fall back to OpenRouter if on-device speech is unavailable", isOn: $settings.cloudFallbackEnabled)
                    Text("Uploads audio to OpenRouter using your saved API key only when Apple speech is unavailable or fails. Silence stays on this Mac.")
                        .font(.caption).foregroundStyle(.secondary)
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
                        let outcome = launchAtLoginGuard.handleChange(
                            enabled: enabled,
                            register: { try SMAppService.mainApp.register() },
                            unregister: { try SMAppService.mainApp.unregister() },
                            currentStatus: { SMAppService.mainApp.status }
                        )
                        if let updatedMessage = outcome.message {
                            message = updatedMessage
                        }
                        if let reverted = outcome.revertedValue {
                            launchAtLogin = reverted
                        }
                    }
            }
            if !message.isEmpty { Text(message).font(.callout).textSelection(.enabled).accessibilityAddTraits(.updatesFrequently) }
        }
        .formStyle(.grouped).padding(12).frame(width: 550, height: 590)
        .onAppear { NSApp.activate() }
        .task(id: shouldLoadCloudModels) {
            if shouldLoadCloudModels {
                if models.isEmpty { await loadModels() }
            } else if message.hasPrefix("Could not refresh models:") {
                message = ""
            }
        }
    }
    static func shouldLoadCloudModels(sttEngine: TranscriptionSelection, cloudFallbackEnabled: Bool) -> Bool {
        sttEngine == .openRouter || cloudFallbackEnabled
    }
    static func isCancellation(_ error: any Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }
    private var shouldLoadCloudModels: Bool {
        Self.shouldLoadCloudModels(sttEngine: settings.sttEngine, cloudFallbackEnabled: settings.cloudFallbackEnabled)
    }
    private func loadModels() async {
        loading = true
        defer { loading = false }
        do {
            models = try await catalog.models()
            if message.hasPrefix("Could not refresh models:") { message = "" }
        } catch {
            guard !Self.isCancellation(error), !Task.isCancelled else { return }
            message = "Could not refresh models: \(error.localizedDescription) Your selected model is still available."
        }
    }
    private var selectedModel: STTModel {
        let trimmed = settings.sttModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return models.first(where: { $0.id == trimmed }) ?? STTModel(id: trimmed, name: trimmed)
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
