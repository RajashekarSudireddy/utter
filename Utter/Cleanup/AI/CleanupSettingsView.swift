import AppKit
import SwiftUI

struct CleanupSettingsView: View {
    @Bindable var settings: CleanupSettings
    @State private var models: [CleanupChatModel] = []
    @State private var loading = false
    @State private var message = ""
    @State private var availability: String?
    @State private var runningApps: [NSRunningApplication] = []
    @State private var selectedApp = ""

    var body: some View {
        Section("AI cleanup") {
            Picker("Engine", selection: $settings.engine) {
                ForEach(CleanupSelection.allCases) { Text($0.title).tag($0) }
            }
            if settings.engine == .openRouter {
                Picker("Cleanup model", selection: $settings.model) {
                    Section("Recommended for dictation") {
                        ForEach(CleanupChatModel.recommendedIDs, id: \.self) { id in
                            Text(models.first(where: { $0.id == id })?.name ?? id).tag(id)
                        }
                    }
                    if !CleanupChatModel.recommendedIDs.contains(settings.model), !models.contains(where: { $0.id == settings.model }) {
                        Text(selectedModel.pickerLabel).tag(settings.model)
                    }
                    Section("All models") {
                        ForEach(models.filter { !CleanupChatModel.recommendedIDs.contains($0.id) }) {
                            Text($0.pickerLabel).tag($0.id)
                        }
                    }
                }
                TextField("Model ID", text: $settings.model)
                    .help("Choose a model above or enter any OpenRouter chat model ID.")
                if selectedModel.isSlowForDictation {
                    Text("Slow, not recommended for dictation. Choose a recommended model for faster cleanup.")
                        .font(.caption).foregroundStyle(.orange)
                }
                HStack {
                    Button("Refresh Cleanup Models") { Task { await loadModels() } }.disabled(loading)
                    if loading { ProgressView().controlSize(.small) }
                }
                Text("Transcripts are sent to OpenRouter for cleanup using your saved API key.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if settings.engine == .onDevice {
                Text((availability ?? AppleFoundationModelsCleanupEngine.unavailableReason(locale: settings.preferredLocale))
                     ?? "Available · Cleanup runs on this Mac. Choose the transcription engine above.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(settings.engine == .off
                 ? "Skips AI cleanup; personal dictionary replacements still apply. Choose an engine to enable cleanup and app tones."
                 : "Removes fillers, fixes punctuation, and applies app tone. Personal dictionary replacements still apply if cleanup is skipped or fails.")
                .font(.caption).foregroundStyle(.secondary)
            if !message.isEmpty {
                Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        Section("App tone overrides") {
            Text("Messaging apps use Casual, email uses Formal, and developer tools use Code. Other apps use Neutral.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(settings.toneOverrides.keys.sorted(), id: \.self) { bundleID in
                HStack {
                    VStack(alignment: .leading) {
                        if let name = runningApps.first(where: { $0.bundleIdentifier == bundleID })?.localizedName {
                            Text(name)
                            Text(bundleID).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        } else {
                            Text(bundleID).textSelection(.enabled)
                        }
                    }
                    Spacer()
                    Picker("Tone for \(bundleID)", selection: Binding(
                        get: { settings.toneOverrides[bundleID] ?? .neutral },
                        set: { settings.toneOverrides[bundleID] = $0 }
                    )) {
                        ForEach(TonePreset.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().frame(width: 100)
                    Button { settings.toneOverrides.removeValue(forKey: bundleID) } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless).accessibilityLabel("Remove tone override for \(bundleID)")
                }
            }
            Picker("Running app", selection: $selectedApp) {
                Text("Choose an app…").tag("")
                ForEach(runningApps, id: \.bundleIdentifier) { app in
                    if let id = app.bundleIdentifier {
                        Text(app.localizedName ?? id).tag(id)
                    }
                }
            }
            HStack {
                Button("Add Override") {
                    settings.toneOverrides[selectedApp] = .resolve(bundleID: selectedApp, overrides: settings.toneOverrides)
                }.disabled(selectedApp.isEmpty)
                Button("Refresh Apps") { refreshApps() }
            }
        }
        .onAppear {
            availability = AppleFoundationModelsCleanupEngine.unavailableReason(locale: settings.preferredLocale)
            refreshApps()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            availability = AppleFoundationModelsCleanupEngine.unavailableReason(locale: settings.preferredLocale)
            refreshApps()
        }
        .task(id: settings.engine) {
            availability = AppleFoundationModelsCleanupEngine.unavailableReason(locale: settings.preferredLocale)
            if settings.engine != .openRouter {
                message = ""
            } else if models.isEmpty {
                await loadModels()
            }
        }
    }

    private var selectedModel: CleanupChatModel {
        let trimmed = settings.model.trimmingCharacters(in: .whitespacesAndNewlines)
        return models.first(where: { $0.id == trimmed })
            ?? CleanupChatModel(id: trimmed, name: trimmed, architecture: nil)
    }

    private func refreshApps() {
        var seen: Set<String> = []
        runningApps = NSWorkspace.shared.runningApplications.filter {
            guard $0.activationPolicy == .regular, let id = $0.bundleIdentifier else { return false }
            return seen.insert(id).inserted
        }.sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
        if !runningApps.contains(where: { $0.bundleIdentifier == selectedApp }) { selectedApp = "" }
    }
    static func isCancellation(_ error: any Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }
    private func loadModels() async {
        loading = true
        defer { loading = false }
        do { models = try await OpenRouterCleanupEngine.models(); message = "" }
        catch {
            guard !Self.isCancellation(error), !Task.isCancelled else { return }
            message = "Could not refresh cleanup models. Enter a model ID or try again."
        }
    }
}
