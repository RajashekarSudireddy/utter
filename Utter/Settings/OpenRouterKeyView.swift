import SwiftUI

struct OpenRouterKeyView: View {
    let store: APIKeyStore
    @State private var key = ""
    @State private var message = ""
    @State private var testing = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let url = URL(string: "https://openrouter.ai/keys") {
                Link("Create a key at openrouter.ai/keys", destination: url)
            }
            SecureField("API key", text: $key, prompt: Text("Paste your OpenRouter API key"))
                .textContentType(.password).disabled(testing)
            HStack {
                Button("Save") {
                    do { try store.save(key); key = ""; failed = false; message = "API key saved." }
                    catch { show(error) }
                }.disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || testing)
                Button("Test key") {
                    testing = true; failed = false; message = "Testing key…"
                    Task {
                        defer { testing = false }
                        do {
                            let candidate = key.trimmingCharacters(in: .whitespacesAndNewlines)
                            let info = try await OpenRouterKeyTest.test(key: candidate.isEmpty ? store.read() : candidate)
                            message = info.message + (candidate.isEmpty ? "" : " Save to use this key.")
                        } catch { show(error) }
                    }
                }.disabled(testing)
                Button("Remove Key") {
                    do { try store.save(""); key = ""; failed = false; message = "API key removed." }
                    catch { show(error) }
                }.disabled(testing)
                if testing { ProgressView().controlSize(.small).accessibilityLabel("Testing OpenRouter key") }
            }
            if !message.isEmpty {
                Text(message).font(.callout).foregroundStyle(failed ? Color.red : Color.secondary)
                    .textSelection(.enabled).accessibilityAddTraits(.updatesFrequently)
            }
            Text("Optional. Stored in a private file on this Mac. Cloud transcription sends audio to OpenRouter; cloud cleanup sends transcript text. Usage costs are billed to your own OpenRouter account.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task {
            do { message = try store.read().isEmpty ? "No key saved. On-device dictation works without one." : "API key saved. Test it to check access." }
            catch { show(error) }
        }
    }
    private func show(_ error: Error) { failed = true; message = error.localizedDescription }
}
