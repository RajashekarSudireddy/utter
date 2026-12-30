import AVFoundation
import Foundation
import os

typealias AudioBufferHandler = @Sendable (AVAudioPCMBuffer) -> Void

@MainActor protocol TranscriptionEngine: Sendable {
    func transcribe(audioURL: URL, hints: [String]?) async throws -> String
    func prewarm()
    func beginRecording(hints: [String]) -> AudioBufferHandler?
    func cancelRecording()
    var preferredLiveAudioFormat: AVAudioFormat? { get }
}
extension TranscriptionEngine {
    func prewarm() {}
    func beginRecording(hints: [String]) -> AudioBufferHandler? { nil }
    func cancelRecording() {}
    var preferredLiveAudioFormat: AVAudioFormat? { nil }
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
    private static let slowIDs: Set<String> = [
        "microsoft/mai-transcribe-2",
        "meta/muse-voice-transcribe-1.0",
        "openai/whisper-large-v3-turbo"
    ]
    func models() async throws -> [STTModel] { try await OpenRouterTranscriptionEngine.models() }
    func isSlow(_ model: STTModel) -> Bool {
        Self.slowIDs.contains(model.id)
    }
}

/// Coalesces `HEAD /api/v1/models` connection prewarming across STT and cleanup engines.
final class OpenRouterConnectionWarmer: @unchecked Sendable {
    static let shared = OpenRouterConnectionWarmer()
    private let cooldownSeconds: TimeInterval

    private struct SessionEntry {
        weak var session: URLSession?
        var lastWarm: TimeInterval
        var inFlight: Bool
    }
    private let entries = OSAllocatedUnfairLock<[ObjectIdentifier: SessionEntry]>(initialState: [:])

    init(cooldownSeconds: TimeInterval = 25) {
        self.cooldownSeconds = cooldownSeconds
    }

    func prewarm(session: URLSession) {
        guard let url = try? OpenRouterEndpoint.url("https://openrouter.ai/api/v1/models") else { return }
        let sessionID = ObjectIdentifier(session)
        let now = ProcessInfo.processInfo.systemUptime
        let shouldFire = entries.withLock { map -> Bool in
            // Prune entries whose sessions have deallocated so reused memory addresses never collide.
            map = map.filter { $0.value.session != nil }
            if let existing = map[sessionID], existing.session === session {
                if existing.inFlight { return false }
                if now - existing.lastWarm < cooldownSeconds { return false }
            }
            map[sessionID] = SessionEntry(session: session, lastWarm: now, inFlight: true)
            return true
        }
        guard shouldFire else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 4
        session.dataTask(with: request) { [weak self, weak session] _, _, _ in
            let activeSession = session
            self?.entries.withLock { map in
                if let activeSession, var entry = map[sessionID], entry.session === activeSession {
                    entry.inFlight = false
                    map[sessionID] = entry
                } else {
                    map.removeValue(forKey: sessionID)
                }
            }
        }.resume()
    }
}

/// Dedicated ephemeral URLSession for OpenRouter API calls (no disk cache/cookies overhead, HTTP/2 keep-alive).
enum OpenRouterNetwork {
    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 6
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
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
    static let englishPrompt = "Transcribe and translate the spoken audio into fluent English. Always output English text only, even when the speaker uses another language or mixes languages."
    private static let jsonDecoder = JSONDecoder()

    static func providerPrompt(for hints: [String]?) -> String {
        guard let hints, !hints.isEmpty else { return englishPrompt }
        let boundedHints = DictionaryHints.bounded(hints)
        guard !boundedHints.isEmpty else { return englishPrompt }
        return englishPrompt + " Expected vocabulary: " + boundedHints.joined(separator: ", ")
    }

    static func transcription(audio: Data, format: String, model: String, key: String, hints: [String]?, language: String? = nil) throws -> URLRequest {
        let sanitizedKey = key.utf8.contains(where: { $0 <= 0x20 }) ? APIKeyStore.normalize(key) : key
        guard !sanitizedKey.isEmpty else {
            throw UtterError.permanent("Add your OpenRouter API key in Settings.")
        }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw UtterError.permanent("Choose a transcription model in Settings.")
        }
        // Serialize small metadata with JSONSerialization and stream raw base64 UTF-8 bytes directly
        // to avoid copying megabytes through String + NSString + JSON '/' escaping.
        var metadata: [String: Any] = [
            "model": trimmedModel,
            "response_format": "json"
        ]
        if let trimmedLanguage = language?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmedLanguage.isEmpty {
            metadata["language"] = trimmedLanguage
        }
        var options: [String: Any] = [:]
        if trimmedModel.hasPrefix("openai/") || trimmedModel.hasPrefix("groq/") {
            let prompt = providerPrompt(for: hints)
            if trimmedModel.hasPrefix("openai/") { options["openai"] = ["prompt": prompt] }
            if trimmedModel.hasPrefix("groq/") { options["groq"] = ["prompt": prompt] }
        }
        if !options.isEmpty { metadata["provider"] = ["options": options] }

        let metadataBytes = try JSONSerialization.data(withJSONObject: metadata)
        let formatJSON = try JSONSerialization.data(withJSONObject: [format])
        // formatJSON is ["wav"], extract `"wav"` slice (drop '[' and ']').
        let quotedFormat = formatJSON.subdata(in: 1..<(formatJSON.count - 1))
        let base64Audio = audio.base64EncodedData()

        var body = Data(capacity: metadataBytes.count + base64Audio.count + quotedFormat.count + 48)
        // Drop trailing '}' from metadataBytes, append `"input_audio":{"format":...,"data":"<base64>"}}`
        body.append(metadataBytes.prefix(metadataBytes.count - 1))
        body.append(contentsOf: #","input_audio":{"format":"#.utf8)
        body.append(quotedFormat)
        body.append(contentsOf: #","data":""#.utf8)
        body.append(base64Audio)
        body.append(contentsOf: #""}}"#.utf8)

        var request = URLRequest(url: try OpenRouterEndpoint.url("https://openrouter.ai/api/v1/audio/transcriptions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("Bearer \(sanitizedKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    static func decode(_ data: Data, status: Int) throws -> String {
        try validate(status, data: data)
        struct UnifiedResponse: Decodable {
            let text: String?
            let error: OpenRouterErrorResponse.APIError?
        }
        let decoded: UnifiedResponse
        do { decoded = try jsonDecoder.decode(UnifiedResponse.self, from: data) }
        catch { throw UtterError.message("OpenRouter returned an unreadable transcript. Try again.") }
        if let error = decoded.error {
            let code = error.code
            if code == 401 { throw UtterError.permanent("OpenRouter rejected the API key. Update it in Settings.") }
            if code == 402 { throw UtterError.permanent("OpenRouter is out of credits. Add credits to your account.") }
            if let message = error.message?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
                if code == 403 { throw UtterError.permanent("OpenRouter request failed: \(message)") }
                throw UtterError.message("OpenRouter request failed: \(message)")
            }
            throw UtterError.message("OpenRouter returned an unreadable transcript. Try again.")
        }
        guard let text = decoded.text else {
            throw UtterError.message("OpenRouter returned an unreadable transcript. Try again.")
        }
        return text
    }

    static func validate(_ status: Int, data: Data) throws {
        switch status {
        case 200..<300: return
        case 401: throw UtterError.permanent("OpenRouter rejected the API key. Update it in Settings.")
        case 402: throw UtterError.permanent("OpenRouter is out of credits. Add credits to your account.")
        case 403:
            if let message = (try? jsonDecoder.decode(OpenRouterErrorResponse.self, from: data))?.error.message?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
                throw UtterError.permanent("OpenRouter request failed (HTTP 403): \(message)")
            }
            throw UtterError.permanent("OpenRouter request failed (HTTP 403). Try again.")
        case 408, 504: throw UtterError.message("Transcription timed out. Try a shorter recording.")
        default:
            if let message = (try? jsonDecoder.decode(OpenRouterErrorResponse.self, from: data))?.error.message?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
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
        OpenRouterConnectionWarmer.shared.prewarm(session: session)
    }
    func transcribe(audioURL: URL, hints: [String]?) async throws -> String {
        try await transcribe(audioURL: audioURL, hints: hints, options: nil)
    }
    func transcribe(audioURL: URL, hints: [String]?, options: CloudTranscriptionOptions?) async throws -> String {
        let model = options?.model ?? settings.sttModel
        let language = options?.language ?? settings.sttLanguage
        let key = try apiKeyStore.read()
        let session = self.session
        return try await Task.detached(priority: .userInitiated) {
            let audio = try Data(contentsOf: audioURL)
            return try await Self.executeTranscription(
                audio: audio,
                format: audioURL.pathExtension,
                model: model,
                language: language,
                key: key,
                hints: hints,
                session: session
            )
        }.value
    }
    func transcribe(audio: Data, hints: [String]?) async throws -> String {
        try await transcribe(audio: audio, hints: hints, options: nil)
    }
    func transcribe(audio: Data, hints: [String]?, options: CloudTranscriptionOptions?) async throws -> String {
        let model = options?.model ?? settings.sttModel
        let language = options?.language ?? settings.sttLanguage
        let key = try apiKeyStore.read()
        let session = self.session
        return try await Task.detached(priority: .userInitiated) {
            try await Self.executeTranscription(
                audio: audio,
                format: "wav",
                model: model,
                language: language,
                key: key,
                hints: hints,
                session: session
            )
        }.value
    }

    nonisolated private static func executeTranscription(
        audio: Data,
        format: String,
        model: String,
        language: String,
        key: String,
        hints: [String]?,
        session: URLSession
    ) async throws -> String {
        let request = try OpenRouterRequestBuilder.transcription(
            audio: audio,
            format: format,
            model: model,
            key: key,
            hints: hints,
            language: language
        )
        do {
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else {
                throw UtterError.message("No response from OpenRouter.")
            }
            return try OpenRouterRequestBuilder.decode(data, status: response.statusCode)
        } catch let error as URLError where error.code == .timedOut {
            throw UtterError.message("Transcription timed out. Try a shorter recording.")
        }
    }

    nonisolated static func models(session: URLSession = .shared) async throws -> [STTModel] {
        try await Task.detached(priority: .utility) {
            var request = URLRequest(url: try OpenRouterEndpoint.url("https://openrouter.ai/api/v1/models?output_modalities=transcription"))
            request.timeoutInterval = 10
            let (data, response) = try await session.data(for: request)
            try OpenRouterRequestBuilder.validate((response as? HTTPURLResponse)?.statusCode ?? 0, data: data)
            struct Response: Decodable { let data: [STTModel] }
            return try JSONDecoder().decode(Response.self, from: data).data.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        }.value
    }
}
