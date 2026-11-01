import SwiftUI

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
    }
}

struct TranscriptionReadiness: Equatable {
    let title: String
    let ready: Bool
    let settings: SettingsSection

    static func rows(engine: TranscriptionSelection, speechReady: Bool, keyReady: Bool) -> [Self] {
        switch engine {
        case .onDevice:
            return [Self(title: "Speech assets", ready: speechReady, settings: .transcription),
                    Self(title: "OpenRouter key (optional)", ready: keyReady, settings: .key)]
        case .openRouter:
            return [Self(title: "OpenRouter key (required)", ready: keyReady, settings: .key)]
        }
    }
}

struct HomeView: View {
    let model: AppModel
    @State private var trial = ""
    private var stats: UsageStats { UsageStats(records: model.personalData.records) }
    private var speechReady: Bool { if case .ready = model.speechAssets.availability { true } else { false } }
    private var keyReady: Bool { (try? model.apiKeyStore.read().isEmpty) == false }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 12) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 48, height: 48)
                    VStack(alignment: .leading) { Text("Utter").font(.largeTitle.bold()); Text("Your voice, wherever you type.").foregroundStyle(.secondary) }
                }
                GroupBox("Readiness") {
                    VStack(spacing: 10) {
                        readiness("Microphone", ready: model.permissions.microphone) { model.showSetup(at: .permissions) }
                        readiness("Accessibility", ready: model.permissions.accessibility) { model.showSetup(at: .permissions) }
                        readiness("Input Monitoring", ready: model.permissions.inputMonitoring) { model.showSetup(at: .permissions) }
                        ForEach(TranscriptionReadiness.rows(engine: model.settings.sttEngine, speechReady: speechReady, keyReady: keyReady), id: \.title) { row in
                            readiness(row.title, ready: row.ready) { model.show(.settings, settings: row.settings) }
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
    private func readiness(_ title: String, ready: Bool, fix: @escaping () -> Void) -> some View {
        HStack {
            Label(title, systemImage: ready ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(ready ? Color.green : Color.primary)
            Spacer()
            if !ready { Button("Fix", action: fix).accessibilityLabel("Fix \(title)") }
        }
    }
}
