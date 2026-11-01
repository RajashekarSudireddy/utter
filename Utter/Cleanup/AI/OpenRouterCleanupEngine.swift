import Foundation

struct CleanupChatModel: Decodable, Identifiable {
    let id: String
    let name: String
    let architecture: Architecture?
    var supported_parameters: [String]? = nil
    var reasoning: Reasoning? = nil
    struct Reasoning: Decodable {
        let mandatory: Bool?
        let default_enabled: Bool?
    }
    static let recommendedIDs = ["google/gemini-2.5-flash-lite", "openai/gpt-4.1-nano", "anthropic/claude-haiku-4.5"]
    var isSlowForDictation: Bool {
        let id = id.lowercased()
        if id == "openrouter/free" || id.hasSuffix(":free") { return true }
        // These measured fast choices support disabling optional reasoning in our request.
        if Self.recommendedIDs.contains(id) { return false }
        let label = (id + " " + name).lowercased()
        let model = id.split(separator: "/").last.map(String.init) ?? id
        return reasoning?.mandatory == true || reasoning?.default_enabled == true
            || supported_parameters?.contains("reasoning") == true
            || label.contains("reasoning") || label.contains("thinking")
            || label.contains("deepseek-r1") || label.contains("qwq")
            || ["o1", "o3", "o4"].contains(where: { model == $0 || model.hasPrefix($0 + "-") })
    }
    var pickerLabel: String {
        isSlowForDictation ? "\(name) — slow, not recommended for dictation" : name
    }
    struct Architecture: Decodable {
        let output_modalities: [String]?
    }
}

struct OpenRouterCleanupRequestBuilder {
    static func request(text: String, prompt: CleanupPromptBuilder, model: String, key: String) throws -> URLRequest {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw UtterError.message("Add your OpenRouter API key in Settings.")
        }
        guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw UtterError.message("Choose a cleanup model in Settings.")
        }
        var request = URLRequest(url: try OpenRouterEndpoint.url("https://openrouter.ai/api/v1/chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = TimedCleanupEngine.deadlineSeconds
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let estimatedInputTokens = (text.utf8.count + 2) / 3
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "temperature": 0, "stream": false,
            "reasoning": ["enabled": false],
            "provider": ["sort": "latency"],
            // Conservative UTF-8 token estimate; allow 2× plus headroom for punctuation and tone.
            "max_tokens": min(16_384, estimatedInputTokens * 2 + 128),
            "messages": [["role": "system", "content": prompt.systemPrompt],
                         ["role": "user", "content": prompt.userPrompt(for: text)]]
        ])
        return request
    }

    static func validate(_ status: Int, data: Data) throws {
        switch status {
        case 200..<300: return
        case 401: throw UtterError.message("OpenRouter rejected the API key. Update it in Settings.")
        case 402: throw UtterError.message("OpenRouter is out of credits.")
        case 408, 504: throw CleanupTimeoutError()
        default:
            if let message = (try? JSONDecoder().decode(OpenRouterErrorResponse.self, from: data))?.error.message?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
                throw UtterError.message("OpenRouter cleanup failed (HTTP \(status)): \(message)")
            }
            throw UtterError.message("OpenRouter cleanup failed (HTTP \(status)).")
        }
    }

    static func decode(_ data: Data, status: Int) throws -> String {
        try validate(status, data: data)
        struct Response: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String? }
                let message: Message
                let finish_reason: String?
            }
            let choices: [Choice]?
            let error: OpenRouterErrorResponse.APIError?
        }
        let response: Response
        do { response = try JSONDecoder().decode(Response.self, from: data) }
        catch { throw UtterError.message("OpenRouter returned an unreadable cleanup response.") }
        guard response.error == nil, let choice = response.choices?.first,
              choice.finish_reason == "stop", let text = choice.message.content,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw UtterError.message("OpenRouter did not return a complete cleaned transcript.")
        }
        return text
    }
}

@MainActor final class OpenRouterCleanupEngine: CleanupEngine {
    private let settings: CleanupSettings
    private let apiKeyStore: APIKeyStore
    private let session: URLSession
    init(settings: CleanupSettings, apiKeyStore: APIKeyStore, session: URLSession = .shared) {
        self.settings = settings; self.apiKeyStore = apiKeyStore; self.session = session
    }
    func clean(_ rawText: String, context: DictationContext) async throws -> String {
        let prompt = CleanupPromptBuilder(tone: .resolve(bundleID: context.bundleID, overrides: settings.toneOverrides), hints: context.hints)
        let request = try OpenRouterCleanupRequestBuilder.request(text: rawText, prompt: prompt, model: settings.model, key: apiKeyStore.read())
        let (data, response) = try await session.data(for: request)
        return try OpenRouterCleanupRequestBuilder.decode(data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    static func models(session: URLSession = .shared) async throws -> [CleanupChatModel] {
        var request = URLRequest(url: try OpenRouterEndpoint.url("https://openrouter.ai/api/v1/models"))
        request.timeoutInterval = 10
        let (data, response) = try await session.data(for: request)
        try OpenRouterCleanupRequestBuilder.validate((response as? HTTPURLResponse)?.statusCode ?? 0, data: data)
        struct Response: Decodable { let data: [CleanupChatModel] }
        return try JSONDecoder().decode(Response.self, from: data).data
            .filter { $0.architecture?.output_modalities?.contains("text") ?? true }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
