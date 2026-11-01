import Foundation
import AVFoundation

typealias AudioBufferHandler = @Sendable (AVAudioPCMBuffer) -> Void

@MainActor protocol TranscriptionEngine {
    func transcribe(audioURL: URL, hints: [String]?) async throws -> String
    func prewarm()
    func beginRecording(hints: [String]) -> AudioBufferHandler?
    func cancelRecording()
}
extension TranscriptionEngine {
    func prewarm() {}
    func beginRecording(hints: [String]) -> AudioBufferHandler? { nil }
    func cancelRecording() {}
}

enum UtterError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let message) = self { return message }; return nil }
}

struct STTModel: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
}

protocol STTModelCatalog {
    func models() async throws -> [STTModel]
    func isSlow(_ model: STTModel) -> Bool
}

struct OpenRouterSTTModelCatalog: STTModelCatalog {
    static let recommendedIDs = ["openai/gpt-4o-mini-transcribe", "deepgram/nova-3"]
    func models() async throws -> [STTModel] { try await OpenRouterTranscriptionEngine.models() }
    func isSlow(_ model: STTModel) -> Bool {
        ["microsoft/mai-transcribe-2", "meta/muse-voice-transcribe-1.0", "openai/whisper-large-v3-turbo"].contains(model.id)
    }
}

struct OpenRouterErrorResponse: Decodable {
    let error: APIError
    struct APIError: Decodable { let message: String? }
}

struct OpenRouterRequestBuilder {
    static func transcription(audio: Data, format: String, model: String, key: String, hints: [String]?, language: String? = nil) throws -> URLRequest {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw UtterError.message("Add your OpenRouter API key in Settings.")
        }
        var body: [String: Any] = [
            "model": model, "input_audio": ["data": audio.base64EncodedString(), "format": format],
            "response_format": "json"
        ]
        if let language, !language.isEmpty { body["language"] = language }
        let hints = DictionaryHints.bounded(hints ?? [])
        if !hints.isEmpty {
            let prompt = "Expected vocabulary: " + hints.joined(separator: ", ")
            // OpenRouter forwards provider options; a top-level prompt is ignored.
            var options: [String: Any] = [:]
            if model.hasPrefix("openai/") { options["openai"] = ["prompt": prompt] }
            if model.hasPrefix("groq/") { options["groq"] = ["prompt": prompt] }
            if !options.isEmpty { body["provider"] = ["options": options] }
        }
        var request = URLRequest(url: try OpenRouterEndpoint.url("https://openrouter.ai/api/v1/audio/transcriptions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    static func decode(_ data: Data, status: Int) throws -> String {
        try validate(status, data: data)
        struct Response: Decodable { let text: String }
        do { return try JSONDecoder().decode(Response.self, from: data).text }
        catch { throw UtterError.message("OpenRouter returned an unreadable transcript. Try again.") }
    }

    static func validate(_ status: Int, data: Data) throws {
        switch status {
        case 200..<300: return
        case 401: throw UtterError.message("OpenRouter rejected the API key. Update it in Settings.")
        case 402: throw UtterError.message("OpenRouter is out of credits. Add credits to your account.")
        case 408, 504: throw UtterError.message("Transcription timed out. Try a shorter recording.")
        default:
            if let message = (try? JSONDecoder().decode(OpenRouterErrorResponse.self, from: data))?.error.message?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
                throw UtterError.message("OpenRouter request failed (HTTP \(status)): \(message)")
            }
            throw UtterError.message("OpenRouter request failed (HTTP \(status)). Try again.")
        }
    }
}

@MainActor final class OpenRouterTranscriptionEngine: CloudAudioTranscribing {
    private let settings: AppSettings
    private let apiKeyStore: APIKeyStore
    private let session: URLSession
    init(settings: AppSettings, apiKeyStore: APIKeyStore, session: URLSession = .shared) {
        self.settings = settings; self.apiKeyStore = apiKeyStore; self.session = session
    }
    func prewarm() {
        guard let url = try? OpenRouterEndpoint.url("https://openrouter.ai/api/v1/models") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 4
        session.dataTask(with: request) { _, _, _ in }.resume()
    }
    func transcribe(audioURL: URL, hints: [String]?) async throws -> String {
        try await transcribe(audio: Data(contentsOf: audioURL), format: audioURL.pathExtension, hints: hints)
    }
    func transcribe(audio: Data, hints: [String]?) async throws -> String {
        try await transcribe(audio: audio, format: "wav", hints: hints)
    }
    private func transcribe(audio: Data, format: String, hints: [String]?) async throws -> String {
        let request = try OpenRouterRequestBuilder.transcription(
            audio: audio, format: format,
            model: settings.sttModel, key: apiKeyStore.read(), hints: hints, language: settings.sttLanguage)
        do {
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw UtterError.message("No response from OpenRouter.") }
            return try OpenRouterRequestBuilder.decode(data, status: response.statusCode)
        } catch let error as URLError where error.code == .timedOut {
            throw UtterError.message("Transcription timed out. Try a shorter recording.")
        }
    }
    static func models(session: URLSession = .shared) async throws -> [STTModel] {
        let url = try OpenRouterEndpoint.url("https://openrouter.ai/api/v1/models?output_modalities=transcription")
        let (data, response) = try await session.data(from: url)
        try OpenRouterRequestBuilder.validate((response as? HTTPURLResponse)?.statusCode ?? 0, data: data)
        struct Response: Decodable { let data: [STTModel] }
        return try JSONDecoder().decode(Response.self, from: data).data.sorted { $0.name < $1.name }
    }
}
