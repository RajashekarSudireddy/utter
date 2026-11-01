import SwiftUI
import AVFoundation

enum MainSection: String, CaseIterable, Identifiable {
    case home = "Home", history = "History", dictionary = "Dictionary", settings = "Settings", about = "About"
    var id: Self { self }
    var icon: String {
        switch self {
        case .home: "house"
        case .history: "clock"
        case .dictionary: "character.book.closed"
        case .settings: "gearshape"
        case .about: "info.circle"
        }
    }
}

enum SettingsSection: String, CaseIterable, Identifiable {
    case general = "General", transcription = "Transcription", cleanup = "AI Cleanup & Tone", key = "OpenRouter Key"
    var id: Self { self }
}

struct MainWindowView: View {
    @Bindable var model: AppModel
    var body: some View {
        Group {
            if model.showingSetup || !model.onboarding.hasCompletedOnboarding {
                SetupView(model: model, close: model.finishSetup)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                NavigationSplitView {
                    List(selection: $model.section) {
                        ForEach(MainSection.allCases.filter { $0 != .about }) { section in
                            Label(section.rawValue, systemImage: section.icon).tag(section)
                        }
                        if model.section == .settings {
                            ForEach(SettingsSection.allCases) { page in
                                Button(page.rawValue) { model.settingsSection = page }
                                    .buttonStyle(.plain).padding(.leading, 24)
                                    .fontWeight(model.settingsSection == page ? .semibold : .regular)
                            }
                        }
                    }
                    .safeAreaInset(edge: .bottom) {
                        Button { model.section = .about } label: { Label("About", systemImage: "info.circle").frame(maxWidth: .infinity, alignment: .leading) }
                            .buttonStyle(.plain).padding()
                    }
                    .navigationSplitViewColumnWidth(min: 180, ideal: 210)
                } detail: {
                    Group {
                        switch model.section {
                        case .home: HomeView(model: model)
                        case .history: HistoryView(store: model.personalData)
                        case .dictionary: DictionaryView(store: model.personalData)
                        case .settings:
                            SettingsView(page: model.settingsSection, settings: model.settings, apiKeyStore: model.apiKeyStore,
                                         speechAssets: model.speechAssets, onHotkeyChange: model.hotkeyChanged)
                                .environment(model.personalData)
                        case .about: AboutView().frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }.navigationTitle(model.section.rawValue)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if (model.permissions.needsRelaunch || model.permissions.relaunchError != nil) && !model.permissions.finishingSetup {
                HStack {
                    if let error = model.permissions.relaunchError {
                        Text(error).foregroundStyle(.red).accessibilityAddTraits(.updatesFrequently)
                    }
                    Spacer()
                    if model.permissions.relaunchError != nil {
                        Button("Try Again") { retryRelaunch() }
                        VStack {
                            Text("Then open Utter again from Applications.").font(.caption)
                            Button("Quit Utter") { model.quitForManualReopen() }
                        }
                    } else {
                        Button("Restart Utter to finish enabling the hotkey") { retryRelaunch() }
                    }
                    Spacer()
                }.padding(8).background(.bar)
            }
        }
    }
    private func retryRelaunch() {
        if model.showingSetup { model.permissions.relaunch(setupStep: model.onboarding.step) }
        else { model.permissions.relaunchHome() }
    }
}

struct Readiness {
    enum Item: String, Identifiable {
        case microphone, accessibility, inputMonitoring, hotkey, speechAssets, key
        var id: Self { self }
    }
    enum Severity { case blocker, warning, optional }
    struct Row: Identifiable {
        let id: Item
        let title: String
        let ready: Bool
        let severity: Severity
    }
    let rows: [Row]
    var ready: Bool { rows.allSatisfy { $0.severity != .blocker || $0.ready } }

    init(engine: TranscriptionSelection, cleanup: CleanupSelection, microphone: Bool,
         accessibility: Bool, inputMonitoring: Bool, tapAvailable: Bool, speechReady: Bool, hasKey: Bool) {
        var result = [
            Row(id: .microphone, title: "Microphone", ready: microphone, severity: .blocker),
            Row(id: .accessibility, title: "Accessibility", ready: accessibility, severity: .blocker),
            Row(id: .inputMonitoring, title: "Input Monitoring", ready: inputMonitoring, severity: .blocker)
        ]
        if inputMonitoring && !tapAvailable {
            result.append(Row(id: .hotkey, title: "Hotkey needs Utter to reopen", ready: false, severity: .blocker))
        }
        if engine == .onDevice {
            let usingFallback = !speechReady && hasKey
            result.append(Row(id: .speechAssets,
                              title: usingFallback ? "Speech model not downloaded, so dictation uses OpenRouter (audio is sent to OpenRouter). Download for on-device." : "Speech assets",
                              ready: speechReady, severity: usingFallback ? .warning : .blocker))
        }
        let severity: Severity = engine == .openRouter ? .blocker : (cleanup == .openRouter ? .warning : .optional)
        let title = severity == .blocker ? "OpenRouter key (required for transcription)" :
            (severity == .warning ? "OpenRouter key (required for AI cleanup; dictation pastes raw)" : "OpenRouter key (optional)")
        result.append(Row(id: .key, title: title, ready: hasKey, severity: severity))
        rows = result
    }
}

struct HomeView: View {
    let model: AppModel
    @State private var trial = ""
    private var stats: UsageStats { UsageStats(records: model.personalData.records) }
    private var speechReady: Bool { if case .ready = model.speechAssets.availability { true } else { false } }
    private var keyReady: Bool { (try? model.apiKeyStore.read().isEmpty) == false }
    private var readinessState: Readiness {
        Readiness(engine: model.settings.sttEngine, cleanup: model.settings.cleanup.engine,
                  microphone: model.permissions.microphone, accessibility: model.permissions.accessibility,
                  inputMonitoring: model.permissions.inputMonitoring, tapAvailable: model.permissions.tapAvailable,
                  speechReady: speechReady, hasKey: keyReady)
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 12) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 48, height: 48)
                    VStack(alignment: .leading) { Text("Utter").font(.largeTitle.bold()); Text("Your voice, wherever you type.").foregroundStyle(.secondary) }
                }
                GroupBox(readinessState.ready ? "Ready to dictate" : "Action needed to dictate") {
                    VStack(spacing: 10) {
                        if model.permissions.finishingSetup {
                            Text("Finishing setup — restarting Utter…").accessibilityAddTraits(.updatesFrequently)
                        }
                        ForEach(readinessState.rows) { row in
                            readiness(row)
                        }
                        if model.settings.sttEngine == .onDevice && model.speechAssets.downloading {
                            if let progress = model.speechAssets.progress { ProgressView(progress).accessibilityLabel("Speech asset download") }
                            else { ProgressView("Preparing speech download…") }
                        }
                        if model.settings.sttEngine == .onDevice, let error = model.speechAssets.errorMessage {
                            Text("Speech download failed: \(error)").foregroundStyle(.red).textSelection(.enabled)
                        }
                    }.padding(8)
                }
                GroupBox("Dictation") {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Hold \(model.settings.hotkey.title), speak, then release to paste. Double-tap to lock; Escape cancels.")
                        TextField("Try dictation here…", text: $trial, axis: .vertical).textFieldStyle(.roundedBorder).accessibilityLabel("Try dictation")
                        HStack {
                            Text(model.pipeline.lastTranscript.isEmpty ? "No dictation yet" : model.pipeline.lastTranscript).lineLimit(3).textSelection(.enabled)
                            Spacer()
                            Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(model.pipeline.lastTranscript, forType: .string) }
                                .disabled(model.pipeline.lastTranscript.isEmpty)
                        }
                    }.padding(8)
                }
                GroupBox("Usage") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Words: \(stats.todayWords) today · \(stats.weekWords) in 7 days · \(stats.allWords) all time")
                        Text("Dictations: \(stats.count) · Average total latency: \(stats.averageLatency.map { String(format: "%.1f s", $0) } ?? "—")")
                        Text("Estimated time saved: \(Int(stats.timeSaved / 60)) min")
                        Text("Estimate uses 40 words per minute and dictations with recorded duration. History retention affects these totals.").font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
            }.padding(28).frame(maxWidth: 800, alignment: .leading)
        }
        .task(id: model.settings.sttLanguage) { await model.speechAssets.refresh(language: model.settings.sttLanguage) }
    }
    private func readiness(_ row: Readiness.Row) -> some View {
        HStack {
            Label(row.title, systemImage: row.ready ? "checkmark.circle.fill" : (row.severity == .warning ? "exclamationmark.triangle.fill" : "circle"))
                .foregroundStyle(row.ready ? Color.green : (row.severity == .warning ? Color.orange : Color.primary))
            Spacer()
            if !row.ready {
                Button(fixLabel(row.id)) { fix(row.id) }
                    .disabled(row.id == .speechAssets && model.speechAssets.downloading)
                    .accessibilityLabel("\(fixLabel(row.id)): \(row.title)")
            }
        }
    }
    private func fixLabel(_ item: Readiness.Item) -> String {
        switch item {
        case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined ? "Request Access" : "Open System Settings"
        case .accessibility: model.permissions.accessibilityRequested ? "Open System Settings" : "Request Access"
        case .inputMonitoring: model.permissions.inputMonitoringRequested ? "Open System Settings" : "Request Access"
        case .hotkey: "Quit and reopen Utter"
        case .speechAssets:
            if case .needsDownload = model.speechAssets.availability { "Download assets" } else { "Open Transcription Settings" }
        case .key: "Open Key Settings"
        }
    }
    private func fix(_ item: Readiness.Item) {
        switch item {
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined { model.permissions.requestMicrophone() }
            else { model.permissions.openPane("Privacy_Microphone") }
        case .accessibility: model.permissions.requestAccessibility()
        case .inputMonitoring: model.permissions.requestInputMonitoring()
        case .hotkey: model.permissions.relaunch(setupStep: .permissions)
        case .speechAssets:
            if case .needsDownload = model.speechAssets.availability {
                Task { await model.speechAssets.download(language: model.settings.sttLanguage) }
            } else { model.show(.settings, settings: .transcription) }
        case .key: model.show(.settings, settings: .key)
        }
    }
}
