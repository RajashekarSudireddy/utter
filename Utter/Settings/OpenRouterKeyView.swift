import SwiftUI

struct OpenRouterKeyView: View {
    let store: APIKeyStore
    private let externalDraft: Binding<String>?
    private let externalError: String?
    @State private var internalDraft = ""
    @State private var message = ""
    @State private var testing = false
    @State private var failed = false

    init(store: APIKeyStore, draft: Binding<String>? = nil, externalError: String? = nil) {
        self.store = store
        self.externalDraft = draft
        self.externalError = externalError
    }

    @MainActor
    static func commitKeyDraft(_ draft: inout String, to store: APIKeyStore) throws {
        let normalized = APIKeyStore.normalize(draft)
        guard !normalized.isEmpty else { return }
        try store.save(normalized)
        draft = ""
    }

    private var keyBinding: Binding<String> {
        externalDraft ?? $internalDraft
    }

    private var normalizedDraft: String {
        APIKeyStore.normalize(keyBinding.wrappedValue)
    }

    var body: some View {
        let hasSavedKey = store.hasKey
        VStack(alignment: .leading, spacing: 12) {
            if let url = URL(string: "https://openrouter.ai/keys") {
                Link("Create a key at openrouter.ai/keys", destination: url)
            }
            SecureField("API key", text: keyBinding, prompt: Text("Paste your OpenRouter API key"))
                .textContentType(.password).disabled(testing)
            HStack {
                Button("Save Key") {
                    do {
                        try store.save(keyBinding.wrappedValue)
                        keyBinding.wrappedValue = ""
                        failed = false
                        message = "API key saved."
                    } catch { show(error) }
                }.disabled(normalizedDraft.isEmpty || testing)
                Button("Test key") {
                    testing = true; failed = false; message = "Testing key…"
                    let candidate = normalizedDraft
                    Task {
                        defer { testing = false }
                        do {
                            let info = try await OpenRouterKeyTest.test(key: candidate.isEmpty ? store.read() : candidate)
                            message = info.message + (candidate.isEmpty ? "" : " Click Save Key to use this key.")
                        } catch { show(error) }
                    }
                }.disabled(testing)
                Button("Remove Key") {
                    do {
                        try store.save("")
                        keyBinding.wrappedValue = ""
                        failed = false
                        message = "API key removed."
                    } catch { show(error) }
                }.disabled(!hasSavedKey || testing)
                if testing { ProgressView().controlSize(.small).accessibilityLabel("Testing OpenRouter key") }
            }
            if let externalError, !externalError.isEmpty {
                Text(externalError).font(.callout).foregroundStyle(Color.red)
                    .textSelection(.enabled).accessibilityAddTraits(.updatesFrequently)
            } else if !message.isEmpty {
                Text(message).font(.callout).foregroundStyle(failed ? Color.red : Color.secondary)
                    .textSelection(.enabled).accessibilityAddTraits(.updatesFrequently)
            }
            Text("Optional. Stored in a private file on this Mac. Cloud transcription sends audio to OpenRouter; cloud cleanup sends transcript text. Usage costs are billed to your own OpenRouter account.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task { refreshStatus() }
        .onChange(of: hasSavedKey) { _, saved in
            guard !testing, !failed else { return }
            if saved && message.hasPrefix("No key saved.") {
                message = "API key saved. Test it to check access."
            } else if !saved && message.hasPrefix("API key saved.") {
                message = "No key saved. On-device dictation works without one."
            }
        }
    }

    private func refreshStatus() {
        do {
            message = try store.read().isEmpty
                ? "No key saved. On-device dictation works without one."
                : "API key saved. Test it to check access."
            failed = false
        } catch {
            show(error)
        }
    }

    private func show(_ error: Error) { failed = true; message = error.localizedDescription }
}
