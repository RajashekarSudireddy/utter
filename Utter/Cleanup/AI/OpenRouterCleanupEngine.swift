import Foundation

struct CleanupChatModel: Decodable, Identifiable, Sendable {
    let id: String
    let name: String
    let architecture: Architecture?
    var supported_parameters: [String]? = nil
    var reasoning: Reasoning? = nil
    struct Reasoning: Decodable, Sendable {
        let mandatory: Bool?
        let default_enabled: Bool?
    }
    static let recommendedIDs = ["google/gemini-2.5-flash-lite", "openai/gpt-4.1-nano", "anthropic/claude-haiku-4.5"]

    static func isReasoningModelID(_ rawID: String) -> Bool {
        UtterCoreBridge.ensureThread()
        return UtterCoreBridge.withUTF8(rawID) { ptr, len in
            utter_cleanup_is_reasoning_model(ptr, len)
        }
    }

    var isSlowForDictation: Bool {
        UtterCoreBridge.ensureThread()
        let mandatory = reasoning?.mandatory == true
        let defaultEnabled = reasoning?.default_enabled == true
        let supportsReasoning = supported_parameters?.contains("reasoning") == true
        return UtterCoreBridge.withUTF8(id) { idPtr, idLen in
            UtterCoreBridge.withUTF8(name) { namePtr, nameLen in
                utter_cleanup_is_slow_model(
                    idPtr, idLen,
                    namePtr, nameLen,
                    mandatory, defaultEnabled, supportsReasoning
                )
            }
        }
    }

    var pickerLabel: String {
        let slow = isSlowForDictation
        return UtterCoreBridge.withUTF8(name) { ptr, len in
            UtterCoreBridge.callStringOrFallback(
                fallback: name,
                initialCapacity: max(128, len + 64)
            ) { outPtr, outLen, outHandle, outStatus in
                utter_cleanup_model_picker_label(ptr, len, slow, outPtr, outLen, outHandle, outStatus)
            }
        }
    }
    struct Architecture: Decodable, Sendable {
        let output_modalities: [String]?
    }
}

struct OpenRouterCleanupRequestBuilder {
    static func request(text: String, prompt: CleanupPromptBuilder, model: String, key: String) throws -> URLRequest {
        let toneCode = UtterCoreBridge.toneCode(prompt.tone)
        let encodedHints = UtterCoreBridge.encodeStringList(prompt.hints)
        let body = try UtterCoreBridge.withUTF8(text) { textPtr, textLen in
            try UtterCoreBridge.withBytes(encodedHints) { hintsPtr, hintsLen in
                try UtterCoreBridge.withUTF8(model) { modelPtr, modelLen in
                    try UtterCoreBridge.withUTF8(key) { keyPtr, keyLen in
                        try UtterCoreBridge.callBytes(initialCapacity: textLen + hintsLen + 4096) { outPtr, outLen, outHandle, outStatus in
                            utter_openrouter_build_cleanup_body(
                                textPtr, textLen,
                                toneCode,
                                hintsPtr, hintsLen,
                                modelPtr, modelLen,
                                keyPtr, keyLen,
                                outPtr, outLen, outHandle, outStatus
                            )
                        }
                    }
                }
            }
        }
        let sanitizedKey = try UtterCoreBridge.withUTF8(key) { keyPtr, keyLen in
            try UtterCoreBridge.callString(initialCapacity: max(128, keyLen)) { outPtr, outLen, outHandle, outStatus in
                utter_openrouter_normalize_key(keyPtr, keyLen, outPtr, outLen, outHandle, outStatus)
            }
        }
        var request = URLRequest(url: try OpenRouterEndpoint.url("https://openrouter.ai/api/v1/chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = TimedCleanupEngine.deadlineSeconds
        request.setValue("Bearer \(sanitizedKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    static func validate(_ status: Int, data: Data) throws {
        let code = Int32(clamping: status)
        _ = try UtterCoreBridge.withData(data) { ptr, len in
            try UtterCoreBridge.callBytes(initialCapacity: 256) { outPtr, outLen, outHandle, outStatus in
                utter_openrouter_validate_cleanup_status(code, ptr, len, outPtr, outLen, outHandle, outStatus)
            }
        }
    }

    static func decode(_ data: Data, status: Int) throws -> String {
        let code = Int32(clamping: status)
        return try UtterCoreBridge.withData(data) { ptr, len in
            try UtterCoreBridge.callString(initialCapacity: max(512, len)) { outPtr, outLen, outHandle, outStatus in
                utter_openrouter_decode_cleanup(code, ptr, len, outPtr, outLen, outHandle, outStatus)
            }
        }
    }
}

@MainActor final class OpenRouterCleanupEngine: CleanupEngine {
    private let settings: CleanupSettings
    private let apiKeyStore: APIKeyStore
    private let session: URLSession
    init(settings: CleanupSettings, apiKeyStore: APIKeyStore, session: URLSession = .shared) {
        self.settings = settings; self.apiKeyStore = apiKeyStore; self.session = session
    }
    func prewarm() {
        guard !AppModel.isRunningTests else { return }
        OpenRouterConnectionWarmer.shared.prewarm(session: session)
    }
    func clean(_ rawText: String, context: DictationContext) async throws -> String {
        let tone = TonePreset.resolve(bundleID: context.bundleID, overrides: settings.toneOverrides)
        let model = settings.model
        let key = try apiKeyStore.read()
        let hints = context.hints
        let session = self.session
        return try await Task.detached(priority: .userInitiated) {
            let prompt = CleanupPromptBuilder(tone: tone, hints: hints)
            let request = try OpenRouterCleanupRequestBuilder.request(text: rawText, prompt: prompt, model: model, key: key)
            let (data, response) = try await session.data(for: request)
            return try OpenRouterCleanupRequestBuilder.decode(data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
        }.value
    }

    nonisolated static func models(session: URLSession = .shared) async throws -> [CleanupChatModel] {
        try await Task.detached(priority: .utility) {
            var request = URLRequest(url: try OpenRouterEndpoint.url("https://openrouter.ai/api/v1/models"))
            request.timeoutInterval = 10
            let (data, response) = try await session.data(for: request)
            let status = Int32(clamping: (response as? HTTPURLResponse)?.statusCode ?? 0)
            let encoded = try UtterCoreBridge.withData(data) { ptr, len in
                try UtterCoreBridge.callBytes(initialCapacity: max(4096, len / 4)) { outPtr, outLen, outHandle, outStatus in
                    utter_openrouter_decode_cleanup_models(status, ptr, len, outPtr, outLen, outHandle, outStatus)
                }
            }
            return UtterCoreBridge.decodeCleanupModels(encoded)
        }.value
    }
}
