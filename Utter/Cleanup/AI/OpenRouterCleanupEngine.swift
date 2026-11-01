import Foundation

struct CleanupChatModel: Decodable, Identifiable {
    let id: String
    let name: String
    let architecture: Architecture?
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
        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "temperature": 0.1, "stream": false,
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
        case 408, 504: throw UtterError.message("Cleanup timed out.")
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
        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/models")!)
        request.timeoutInterval = 10
        let (data, response) = try await session.data(for: request)
        try OpenRouterCleanupRequestBuilder.validate((response as? HTTPURLResponse)?.statusCode ?? 0, data: data)
        struct Response: Decodable { let data: [CleanupChatModel] }
        return try JSONDecoder().decode(Response.self, from: data).data
            .filter { $0.architecture?.output_modalities?.contains("text") ?? true }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
