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

enum SidebarItem: Hashable {
    case home, history, dictionary, settings(SettingsSection), about

    init(section: MainSection, settings: SettingsSection = .general) {
        switch section {
        case .home: self = .home
        case .history: self = .history
        case .dictionary: self = .dictionary
        case .settings: self = .settings(settings)
        case .about: self = .about
        }
    }

    var title: String {
        switch self {
        case .home: "Home"
        case .history: "History"
        case .dictionary: "Dictionary"
        case .settings(let page): "Settings — \(page.rawValue)"
        case .about: "About"
        }
    }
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
                    List(selection: $model.sidebarItem) {
                        Label("Home", systemImage: "house").tag(SidebarItem.home)
                        Label("History", systemImage: "clock").tag(SidebarItem.history)
                        Label("Dictionary", systemImage: "character.book.closed").tag(SidebarItem.dictionary)
                        Section("Settings") {
                            ForEach(SettingsSection.allCases) { page in
                                Text(page.rawValue).tag(SidebarItem.settings(page))
                            }
                        }
                        Label("About", systemImage: "info.circle").tag(SidebarItem.about)
                    }
                    .navigationSplitViewColumnWidth(min: 180, ideal: 210)
                } detail: {
                    Group {
                        switch model.sidebarItem {
                        case .home: HomeView(model: model)
                        case .history: HistoryView(store: model.personalData)
                        case .dictionary: DictionaryView(store: model.personalData)
                        case .settings(let page):
                            SettingsView(page: page, settings: model.settings, apiKeyStore: model.apiKeyStore,
                                         speechAssets: model.speechAssets, onHotkeyChange: model.hotkeyChanged)
                                .environment(model.personalData)
                        case .about: AboutView().frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }.navigationTitle(model.sidebarItem.title)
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
        var caption: String? = nil
    }
    let rows: [Row]
    var ready: Bool { rows.allSatisfy { $0.severity != .blocker || $0.ready } }
    var allReady: Bool { rows.allSatisfy { $0.ready || $0.severity == .optional } }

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
        let caption = severity == .blocker ? "Required for transcription." :
            (severity == .warning ? "Required for AI cleanup; dictation pastes raw without it." : nil)
        result.append(Row(id: .key, title: "OpenRouter key", ready: hasKey, severity: severity,
                          caption: hasKey ? nil : caption))
        rows = result
    }
}

struct HomeView: View {
    let model: AppModel
    @State private var trial = ""
    @State private var showReadinessDetails = false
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
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 36, height: 36)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Utter").font(.headline)
                        Text("Your voice, wherever you type.").foregroundStyle(.secondary)
                    }
                }
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        if readinessState.allReady && !model.permissions.finishingSetup {
                            HStack {
                                Label("Ready to dictate — \(model.settings.hotkey.title) to talk", systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                Spacer()
                                Button(showReadinessDetails ? "Hide Details" : "Details") { showReadinessDetails.toggle() }
                            }
                        }
                        if !readinessState.allReady || showReadinessDetails || model.permissions.finishingSetup {
                            if model.permissions.finishingSetup {
                                Text("Finishing setup — restarting Utter…").accessibilityAddTraits(.updatesFrequently)
                            }
                            ForEach(readinessState.rows) { row in readiness(row) }
                        }
                        if model.settings.sttEngine == .onDevice && model.speechAssets.downloading {
                            if let progress = model.speechAssets.progress { ProgressView(progress).accessibilityLabel("Speech asset download") }
                            else { ProgressView("Preparing speech download…") }
                        }
                        if model.settings.sttEngine == .onDevice, let error = model.speechAssets.errorMessage {
                            Text("Speech download failed: \(error)").foregroundStyle(.red).textSelection(.enabled)
                        }
                    }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    sectionHeader(readinessState.ready ? "Readiness" : "Action needed to dictate")
                }
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 5) {
                            Text("Hold")
                            Text(hotkeyBadge).padding(.horizontal, 6).padding(.vertical, 2)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                            Text("to speak, then release to paste.")
                        }
                        Text("Double-tap to lock; Escape cancels.").foregroundStyle(.secondary)
                        TextField("Try dictation here…", text: $trial, axis: .vertical).textFieldStyle(.roundedBorder).accessibilityLabel("Try dictation")
                        if model.pipeline.lastTranscript.isEmpty {
                            Text("No dictation yet").foregroundStyle(.secondary)
                        } else {
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 4) {
                                    if let last = model.lastDictation, last.cleaned == model.pipeline.lastTranscript {
                                        Text("\(last.app.appName) · \(last.timestamp.formatted(date: .abbreviated, time: .shortened))")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text(model.pipeline.lastTranscript).lineLimit(2).textSelection(.enabled)
                                }
                                Spacer()
                                Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(model.pipeline.lastTranscript, forType: .string) }
                            }
                        }
                    }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                } label: { sectionHeader("Dictation") }
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .top, spacing: 12) {
                            stat("\(stats.todayWords)", "Words today")
                            stat("\(stats.weekWords)", "Words in 7 days")
                            stat("\(stats.count)", "Dictations")
                            stat("\(Int(stats.timeSaved / 60))", "Time saved (min)")
                        }
                        Text("Average latency: \(stats.averageLatency.map { String(format: "%.1f s", $0) } ?? "—")")
                        Text("Estimate assumes 40 wpm typing. Totals come from saved history and decrease when history is pruned or turned off.")
                        if model.personalData.settings.retention == .off {
                            HStack {
                                Text("History is off, so usage isn't tracked.")
                                Button("Open General Settings") { model.show(.settings, settings: .general) }
                                    .buttonStyle(.link)
                            }
                        }
                    }.font(.caption).foregroundStyle(.secondary).padding(8).frame(maxWidth: .infinity, alignment: .leading)
                } label: { sectionHeader("Usage") }
            }
            .padding(20).padding(.top, 32)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .task(id: model.settings.sttLanguage) { await model.speechAssets.refresh(language: model.settings.sttLanguage) }
    }
    private var hotkeyBadge: String {
        switch model.settings.hotkey {
        case .rightOption: "⌥ Right Option"
        case .rightCommand: "⌘ Right Command"
        case .fn: "Fn"
        case .controlOption: "⌃⌥ Control + Option"
        }
    }
    private func sectionHeader(_ title: String) -> some View {
        Text(title).font(.headline).foregroundStyle(.secondary)
    }
    private func stat(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(.title2.weight(.semibold)).monospacedDigit().foregroundStyle(.primary)
            Text(label).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func readiness(_ row: Readiness.Row) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Label(row.title, systemImage: row.ready ? "checkmark.circle.fill" : (row.severity == .warning ? "exclamationmark.triangle.fill" : "circle"))
                    .foregroundStyle(row.ready ? Color.green : (row.severity == .warning ? Color.orange : Color.primary))
                if let caption = row.caption { Text(caption).font(.caption).foregroundStyle(.secondary).padding(.leading, 20) }
            }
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
