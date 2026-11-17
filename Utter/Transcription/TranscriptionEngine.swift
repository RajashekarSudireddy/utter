import Foundation
import AVFoundation

typealias AudioBufferHandler = @Sendable (AVAudioPCMBuffer) -> Void

@MainActor protocol TranscriptionEngine: Sendable {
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

enum UtterError: LocalizedError, Equatable, Sendable {
    case message(String)
    case permanent(String)

    var errorDescription: String? {
        switch self {
        case .message(let message), .permanent(let message):
            return message
        }
    }

    var isPermanent: Bool {
        if case .permanent = self { return true }
        return false
    }
}

struct STTModel: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
}

protocol STTModelCatalog: Sendable {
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

struct OpenRouterErrorResponse: Decodable, Sendable {
    let error: APIError
    struct APIError: Decodable, Sendable {
        let message: String?
        let code: Int?
        init(message: String?, code: Int? = nil) {
            self.message = message
            self.code = code
        }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            message = try container.decodeIfPresent(String.self, forKey: .message)
            if let intCode = try? container.decodeIfPresent(Int.self, forKey: .code) {
                code = intCode
            } else if let strCode = try? container.decodeIfPresent(String.self, forKey: .code) {
                code = Int(strCode)
            } else {
                code = nil
            }
        }
        private enum CodingKeys: String, CodingKey { case message, code }
    }
}

struct OpenRouterRequestBuilder {
    static func transcription(audio: Data, format: String, model: String, key: String, hints: [String]?, language: String? = nil) throws -> URLRequest {
        let sanitizedKey = key.components(separatedBy: .whitespacesAndNewlines).joined()
        guard !sanitizedKey.isEmpty else {
            throw UtterError.permanent("Add your OpenRouter API key in Settings.")
        }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw UtterError.permanent("Choose a transcription model in Settings.")
        }
        var body: [String: Any] = [
            "model": trimmedModel, "input_audio": ["data": audio.base64EncodedString(), "format": format],
            "response_format": "json"
        ]
        if let trimmedLanguage = language?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmedLanguage.isEmpty {
            body["language"] = trimmedLanguage
        }
        let hints = DictionaryHints.bounded(hints ?? [])
            .map { $0.components(separatedBy: .newlines).joined(separator: " ") }
            .filter { !$0.isEmpty }
        if !hints.isEmpty {
            let prompt = "Expected vocabulary: " + hints.joined(separator: ", ")
            // OpenRouter forwards provider options; a top-level prompt is ignored.
            var options: [String: Any] = [:]
            if trimmedModel.hasPrefix("openai/") { options["openai"] = ["prompt": prompt] }
            if trimmedModel.hasPrefix("groq/") { options["groq"] = ["prompt": prompt] }
            if !options.isEmpty { body["provider"] = ["options": options] }
        }
        var request = URLRequest(url: try OpenRouterEndpoint.url("https://openrouter.ai/api/v1/audio/transcriptions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("Bearer \(sanitizedKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    static func decode(_ data: Data, status: Int) throws -> String {
        try validate(status, data: data)
        if let errorResponse = try? JSONDecoder().decode(OpenRouterErrorResponse.self, from: data) {
            let code = errorResponse.error.code
            if code == 401 { throw UtterError.permanent("OpenRouter rejected the API key. Update it in Settings.") }
            if code == 402 { throw UtterError.permanent("OpenRouter is out of credits. Add credits to your account.") }
            if let message = errorResponse.error.message?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
                if code == 403 { throw UtterError.permanent("OpenRouter request failed: \(message)") }
                throw UtterError.message("OpenRouter request failed: \(message)")
            }
            throw UtterError.message("OpenRouter returned an unreadable transcript. Try again.")
        }
        struct Response: Decodable { let text: String }
        do { return try JSONDecoder().decode(Response.self, from: data).text }
        catch { throw UtterError.message("OpenRouter returned an unreadable transcript. Try again.") }
    }

    static func validate(_ status: Int, data: Data) throws {
        switch status {
        case 200..<300: return
        case 401: throw UtterError.permanent("OpenRouter rejected the API key. Update it in Settings.")
        case 402: throw UtterError.permanent("OpenRouter is out of credits. Add credits to your account.")
        case 403:
            if let message = (try? JSONDecoder().decode(OpenRouterErrorResponse.self, from: data))?.error.message?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
                throw UtterError.permanent("OpenRouter request failed (HTTP 403): \(message)")
            }
            throw UtterError.permanent("OpenRouter request failed (HTTP 403). Try again.")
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
        try await transcribe(audioURL: audioURL, hints: hints, options: nil)
    }
    func transcribe(audioURL: URL, hints: [String]?, options: CloudTranscriptionOptions?) async throws -> String {
        try await transcribe(audio: Data(contentsOf: audioURL), format: audioURL.pathExtension, hints: hints, options: options)
    }
    func transcribe(audio: Data, hints: [String]?) async throws -> String {
        try await transcribe(audio: audio, hints: hints, options: nil)
    }
    func transcribe(audio: Data, hints: [String]?, options: CloudTranscriptionOptions?) async throws -> String {
        try await transcribe(audio: audio, format: "wav", hints: hints, options: options)
    }
    private func transcribe(audio: Data, format: String, hints: [String]?, options: CloudTranscriptionOptions?) async throws -> String {
        let model = options?.model ?? settings.sttModel
        let language = options?.language ?? settings.sttLanguage
        let request = try OpenRouterRequestBuilder.transcription(
            audio: audio, format: format,
            model: model, key: apiKeyStore.read(), hints: hints, language: language)
        do {
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw UtterError.message("No response from OpenRouter.") }
            return try OpenRouterRequestBuilder.decode(data, status: response.statusCode)
        } catch let error as URLError where error.code == .timedOut {
            throw UtterError.message("Transcription timed out. Try a shorter recording.")
        }
    }
    static func models(session: URLSession = .shared) async throws -> [STTModel] {
        var request = URLRequest(url: try OpenRouterEndpoint.url("https://openrouter.ai/api/v1/models?output_modalities=transcription"))
        request.timeoutInterval = 10
        let (data, response) = try await session.data(for: request)
        try OpenRouterRequestBuilder.validate((response as? HTTPURLResponse)?.statusCode ?? 0, data: data)
        struct Response: Decodable { let data: [STTModel] }
        return try JSONDecoder().decode(Response.self, from: data).data.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }
}
