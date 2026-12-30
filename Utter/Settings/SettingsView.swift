import ServiceManagement
import SwiftUI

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
    @Bindable var model: AppModel
    var catalog: any STTModelCatalog = OpenRouterSTTModelCatalog()

    @State private var permissionsExpanded: Bool
    @State private var tryItExpanded: Bool
    @State private var trialText = ""
    @State private var modelCatalogMessage = ""
    @State private var launchAtLoginMessage = ""
    @State private var models: [STTModel] = []
    @State private var modelsByID: [String: STTModel] = [:]
    @State private var otherModels: [(id: String, label: String)] = []
    @State private var loading = false
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var launchAtLoginGuard = LaunchAtLoginGuard()
    @FocusState private var tryItFocused: Bool

    private static let recommendedSTTSet: Set<String> = Set(OpenRouterSTTModelCatalog.recommendedIDs)

    init(model: AppModel, catalog: any STTModelCatalog = OpenRouterSTTModelCatalog()) {
        self.model = model
        self.catalog = catalog
        let expandPermissions = Self.shouldAutoExpandPermissions(
            permissionsReady: model.permissions.ready,
            hasCompletedOnboarding: model.onboarding.hasCompletedOnboarding,
            focusPermissions: model.focusPermissionsOnSession || model.permissionsFocusRequestID > 0
        )
        _permissionsExpanded = State(initialValue: expandPermissions)
        _tryItExpanded = State(initialValue: !model.onboarding.hasCompletedOnboarding)
    }

    private var settings: AppSettings { model.settings }

    var body: some View {
        @Bindable var settings = model.settings
        ScrollViewReader { proxy in
            Form {
                if !model.onboarding.hasCompletedOnboarding {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .firstTextBaseline) {
                                Label("Welcome to Utter", systemImage: "waveform")
                                    .font(.headline)
                                Spacer()
                                Button("Dismiss") {
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        model.onboarding.complete()
                                    }
                                }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.secondary)
                                .controlSize(.small)
                            }
                            Text("Hold \(settings.hotkey.title), speak, and release to paste into any Mac app.")
                                .font(.subheadline)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("On-device speech and Apple Intelligence stay on this Mac; OpenRouter cloud models are optional.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 2)
                    }
                    .id("welcome")
                }

                Section {
                    DisclosureGroup(isExpanded: $permissionsExpanded) {
                        PermissionsView(
                            permissions: model.permissions,
                            relaunch: { model.permissions.relaunchReopeningSettings() }
                        )
                        .padding(.top, 8)
                    } label: {
                        let summary = Self.permissionsSummary(
                            microphone: model.permissions.microphone,
                            accessibility: model.permissions.accessibility,
                            inputMonitoring: model.permissions.inputMonitoring,
                            tapAvailable: model.permissions.tapAvailable
                        )
                        HStack {
                            Label("Permissions", systemImage: "hand.raised")
                                .font(.headline)
                            Spacer()
                            Label(summary.title, systemImage: summary.symbol)
                                .font(.callout)
                                .foregroundStyle(summary.isReady ? Color.green : Color.orange)
                        }
                    }
                }
                .id("permissions")

                Section {
                    DisclosureGroup(isExpanded: $tryItExpanded) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Click the field below, hold \(settings.hotkey.title) while speaking, and release to test transcription, cleanup, and dictionary replacements.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            TextField("Click here and hold \(settings.hotkey.title) to dictate…", text: $trialText, axis: .vertical)
                                .lineLimit(3...5)
                                .textFieldStyle(.roundedBorder)
                                .focused($tryItFocused)
                                .accessibilityLabel("Try dictation")
                            HStack(spacing: 8) {
                                if !model.permissions.ready {
                                    Label("Grant all permissions above before dictating.", systemImage: "exclamationmark.triangle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                } else if model.onboarding.didDictate && !trialText.isEmpty && model.pipeline.state == .idle {
                                    Label("It worked. You’re ready to dictate in other apps.", systemImage: "checkmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.green)
                                        .accessibilityAddTraits(.updatesFrequently)
                                } else {
                                    Text(model.pipeline.state.label)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if !trialText.isEmpty {
                                    Button("Clear") {
                                        trialText = ""
                                        model.onboarding.didDictate = false
                                    }
                                    .controlSize(.small)
                                }
                            }
                        }
                        .padding(.top, 6)
                    } label: {
                        HStack {
                            Label("Try Dictation", systemImage: "waveform.and.mic")
                                .font(.headline)
                            Spacer()
                            if !tryItExpanded {
                                Text("Test \(settings.hotkey.title)")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .id("try-dictation")

                Section("Dictation") {
                    Picker("Hotkey", selection: $settings.hotkey) {
                        ForEach(HotkeyPreset.allCases) { Text($0.title).tag($0) }
                    }
                    .onChange(of: settings.hotkey) { model.hotkeyChanged() }
                    Text("Hold for 150 ms to talk; release to paste. Double-tap to lock recording, then tap once to stop. Esc cancels. Recordings stop at 10 minutes.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("For Fn, set “Press 🌐 key to” to “Do Nothing” in System Settings → Keyboard. Modifier shortcuts may also affect the focused app.")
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
                        if !settings.sttLanguage.isEmpty, !Self.languageCodes.contains(settings.sttLanguage) {
                            Text(settings.sttLanguage).tag(settings.sttLanguage)
                        }
                    }.disabled(model.speechAssets.downloading)
                    if settings.sttEngine == .onDevice {
                        SpeechAssetsView(
                            assets: model.speechAssets,
                            language: settings.sttLanguage,
                            isWindowOpen: { model.isSettingsOpen }
                        )
                        Toggle("Fall back to OpenRouter if on-device speech is unavailable", isOn: $settings.cloudFallbackEnabled)
                        Text("Uploads audio to OpenRouter using your saved API key only when Apple speech is unavailable or fails. Silence stays on this Mac.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if shouldLoadCloudModels {
                        let currentSelected = selectedModel
                        Picker("Transcription model", selection: $settings.sttModel) {
                            Section("Recommended for dictation") {
                                ForEach(OpenRouterSTTModelCatalog.recommendedIDs, id: \.self) { id in
                                    Text(modelsByID[id]?.name ?? id).tag(id)
                                }
                            }
                            if !Self.recommendedSTTSet.contains(settings.sttModel), modelsByID[settings.sttModel] == nil {
                                Text(modelLabel(currentSelected)).tag(settings.sttModel)
                            }
                            Section("All models") {
                                ForEach(otherModels, id: \.id) { entry in
                                    Text(entry.label).tag(entry.id)
                                }
                            }
                        }
                        .help("Used by OpenRouter cloud transcription and Apple speech fallback.")
                        if catalog.isSlow(currentSelected) {
                            Text("Slow, not recommended for dictation. Choose a recommended model for faster cloud transcription.")
                                .font(.caption).foregroundStyle(.orange)
                        }
                        HStack {
                            Button("Refresh Models") { Task { await loadModels() } }.disabled(loading)
                            if loading { ProgressView().controlSize(.small) }
                        }
                        if !modelCatalogMessage.isEmpty {
                            Text(modelCatalogMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .accessibilityAddTraits(.updatesFrequently)
                        }
                    }
                }

                CleanupSettingsView(settings: settings.cleanup, isWindowOpen: { model.isSettingsOpen })

                Section("OpenRouter") {
                    OpenRouterKeyView(store: model.apiKeyStore, draft: $model.openRouterKeyDraft)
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
                                launchAtLoginMessage = updatedMessage
                            }
                            if let reverted = outcome.revertedValue {
                                launchAtLogin = reverted
                            }
                        }
                    if !launchAtLoginMessage.isEmpty {
                        Text(launchAtLoginMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .accessibilityAddTraits(.updatesFrequently)
                    }
                }
            }
            .formStyle(.grouped)
            .frame(minWidth: 540, idealWidth: 580, maxWidth: .infinity, minHeight: 480, idealHeight: 680, maxHeight: .infinity)
            .onChange(of: model.settingsSessionID) { _, _ in
                permissionsExpanded = Self.shouldAutoExpandPermissions(
                    permissionsReady: model.permissions.ready,
                    hasCompletedOnboarding: model.onboarding.hasCompletedOnboarding,
                    focusPermissions: model.focusPermissionsOnSession
                )
                tryItExpanded = !model.onboarding.hasCompletedOnboarding
                tryItFocused = false
                model.isTryDictationFocused = false
                let targetID = !model.onboarding.hasCompletedOnboarding && !model.focusPermissionsOnSession
                    ? "welcome"
                    : "permissions"
                proxy.scrollTo(targetID, anchor: .top)
            }
            .onChange(of: model.permissionsFocusRequestID) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) {
                    permissionsExpanded = true
                    proxy.scrollTo("permissions", anchor: .top)
                }
            }
            .onChange(of: model.permissions.ready) { _, ready in
                if !ready {
                    withAnimation(.easeOut(duration: 0.2)) {
                        permissionsExpanded = true
                    }
                } else {
                    withAnimation(.easeOut(duration: 0.2)) {
                        permissionsExpanded = false
                    }
                }
            }
            .onChange(of: model.onboarding.hasCompletedOnboarding) { _, completed in
                if completed, model.permissions.ready {
                    withAnimation(.easeOut(duration: 0.2)) {
                        permissionsExpanded = false
                    }
                }
            }
            .onChange(of: tryItFocused) { _, focused in
                model.isTryDictationFocused = focused
            }
            .onChange(of: tryItExpanded) { _, expanded in
                if !expanded {
                    tryItFocused = false
                    model.isTryDictationFocused = false
                }
            }
            .onDisappear {
                tryItFocused = false
                model.isTryDictationFocused = false
            }
            .task(id: shouldLoadCloudModels) {
                if shouldLoadCloudModels {
                    if models.isEmpty { await loadModels() }
                } else {
                    modelCatalogMessage = ""
                }
            }
        }
    }

    static func shouldAutoExpandPermissions(
        permissionsReady: Bool,
        hasCompletedOnboarding: Bool,
        focusPermissions: Bool
    ) -> Bool {
        !permissionsReady || !hasCompletedOnboarding || focusPermissions
    }

    static func permissionsSummary(
        microphone: Bool,
        accessibility: Bool,
        inputMonitoring: Bool,
        tapAvailable: Bool
    ) -> (title: String, symbol: String, isReady: Bool) {
        if microphone && accessibility && inputMonitoring && tapAvailable {
            return ("All permissions granted", "checkmark.circle.fill", true)
        }
        let missingCount = [!microphone, !accessibility, !inputMonitoring].filter { $0 }.count
        if missingCount == 0 {
            return ("Action required (reopen Utter)", "exclamationmark.triangle.fill", false)
        }
        return ("Action required (\(missingCount) missing)", "exclamationmark.triangle.fill", false)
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
            let loaded = try await catalog.models()
            models = loaded
            var lookup: [String: STTModel] = [:]
            lookup.reserveCapacity(loaded.count)
            var others: [(id: String, label: String)] = []
            others.reserveCapacity(loaded.count)
            for model in loaded {
                lookup[model.id] = model
                if !Self.recommendedSTTSet.contains(model.id) {
                    others.append((id: model.id, label: modelLabel(model)))
                }
            }
            modelsByID = lookup
            otherModels = others
            modelCatalogMessage = ""
        } catch {
            guard !Self.isCancellation(error), !Task.isCancelled else { return }
            modelCatalogMessage = "Could not refresh models: \(error.localizedDescription) Your selected model is still available."
        }
    }

    private var selectedModel: STTModel {
        let trimmed = settings.sttModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return modelsByID[trimmed] ?? STTModel(id: trimmed, name: trimmed)
    }

    private func modelLabel(_ model: STTModel) -> String {
        catalog.isSlow(model) ? "\(model.name) — slow, not recommended for dictation" : model.name
    }

    private static let languages: [(code: String, name: String)] = Locale.LanguageCode.isoLanguageCodes
        .filter { $0.identifier.count == 2 }
        .compactMap { code in
            Locale.current.localizedString(forLanguageCode: code.identifier).map { (code.identifier, $0.capitalized) }
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

    private static let languageCodes: Set<String> = Set(languages.map(\.code))
}
