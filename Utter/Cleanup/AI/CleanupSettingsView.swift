import AppKit
import SwiftUI

struct CleanupSettingsView: View {
    @Bindable var settings: CleanupSettings
    var isWindowOpen: () -> Bool = { true }

    @State private var models: [CleanupChatModel] = []
    @State private var modelsByID: [String: CleanupChatModel] = [:]
    @State private var otherModels: [(id: String, label: String)] = []
    @State private var loading = false
    @State private var message = ""
    @State private var availability: String?
    @State private var runningApps: [NSRunningApplication] = []
    @State private var appNamesByBundleID: [String: String] = [:]
    @State private var selectedApp = ""

    private static let recommendedIDSet: Set<String> = Set(CleanupChatModel.recommendedIDs)

    var body: some View {
        Section("AI cleanup") {
            Picker("Engine", selection: $settings.engine) {
                ForEach(CleanupSelection.allCases) { Text($0.title).tag($0) }
            }
            if settings.engine == .openRouter {
                let currentSelected = selectedModel
                Picker("Cleanup model", selection: $settings.model) {
                    Section("Recommended for dictation") {
                        ForEach(CleanupChatModel.recommendedIDs, id: \.self) { id in
                            Text(modelsByID[id]?.name ?? id).tag(id)
                        }
                    }
                    if !Self.recommendedIDSet.contains(settings.model), modelsByID[settings.model] == nil {
                        Text(currentSelected.pickerLabel).tag(settings.model)
                    }
                    Section("All models") {
                        ForEach(otherModels, id: \.id) { entry in
                            Text(entry.label).tag(entry.id)
                        }
                    }
                }
                TextField("Model ID", text: $settings.model)
                    .help("Choose a model above or enter any OpenRouter chat model ID.")
                if currentSelected.isSlowForDictation {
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
                Text(availability ?? "Available · Cleanup runs on this Mac. Choose the transcription engine above.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(settings.engine == .off
                 ? "Skips AI cleanup for English; non-English speech still translates to English when an engine is available, and personal dictionary replacements apply."
                 : "Translates non-English speech to English, removes fillers, fixes punctuation, and applies app tone. Personal dictionary replacements still apply if cleanup is skipped or fails.")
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
                        if let name = appNamesByBundleID[bundleID] {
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
            refreshApps()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard isWindowOpen() else { return }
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
        return modelsByID[trimmed]
            ?? CleanupChatModel(id: trimmed, name: trimmed, architecture: nil)
    }

    private func refreshApps() {
        var seen: Set<String> = []
        var names: [String: String] = [:]
        runningApps = NSWorkspace.shared.runningApplications.filter {
            guard $0.activationPolicy == .regular, let id = $0.bundleIdentifier else { return false }
            let inserted = seen.insert(id).inserted
            if inserted, let name = $0.localizedName {
                names[id] = name
            }
            return inserted
        }.sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
        appNamesByBundleID = names
        if !selectedApp.isEmpty, !seen.contains(selectedApp) { selectedApp = "" }
    }
    static func isCancellation(_ error: any Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }
    private func loadModels() async {
        loading = true
        defer { loading = false }
        do {
            let loaded = try await OpenRouterCleanupEngine.models()
            models = loaded
            var lookup: [String: CleanupChatModel] = [:]
            lookup.reserveCapacity(loaded.count)
            var others: [(id: String, label: String)] = []
            others.reserveCapacity(loaded.count)
            for model in loaded {
                lookup[model.id] = model
                if !Self.recommendedIDSet.contains(model.id) {
                    others.append((id: model.id, label: model.pickerLabel))
                }
            }
            modelsByID = lookup
            otherModels = others
            message = ""
        } catch {
            guard !Self.isCancellation(error), !Task.isCancelled else { return }
            message = "Could not refresh cleanup models. Enter a model ID or try again."
        }
    }
}
