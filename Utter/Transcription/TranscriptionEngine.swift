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
    func models() async throws -> [STTModel] { try await OpenRouterTranscriptionEngine.models() }
    func isSlow(_ model: STTModel) -> Bool {
        UtterCoreBridge.ensureThread()
        return UtterCoreBridge.withUTF8(model.id) { ptr, len in
            utter_openrouter_is_slow_stt_model(ptr, len)
        }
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

struct OpenRouterRequestBuilder {
    static let englishPrompt = "Transcribe and translate the spoken audio into fluent English. Always output English text only, even when the speaker uses another language or mixes languages."

    static func providerPrompt(for hints: [String]?) -> String {
        guard let hints, !hints.isEmpty else { return englishPrompt }
        let encodedHints = UtterCoreBridge.encodeStringList(hints)
        return UtterCoreBridge.withBytes(encodedHints) { ptr, len in
            UtterCoreBridge.callStringOrFallback(
                fallback: englishPrompt,
                initialCapacity: max(512, englishPrompt.utf8.count + len + 64)
            ) { outPtr, outLen, outHandle, outStatus in
                utter_openrouter_provider_prompt(ptr, len, outPtr, outLen, outHandle, outStatus)
            }
        }
    }

    static func transcription(audio: Data, format: String, model: String, key: String, hints: [String]?, language: String? = nil) throws -> URLRequest {
        let hasLanguage = language != nil
        let languageValue = language ?? ""
        let hasHints = hints != nil
        let encodedHints = hints.map(UtterCoreBridge.encodeStringList) ?? []
        let initialCapacity = (audio.count * 4) / 3 + 1024
        let body = try UtterCoreBridge.withData(audio) { audioPtr, audioLen in
            try UtterCoreBridge.withUTF8(format) { formatPtr, formatLen in
                try UtterCoreBridge.withUTF8(model) { modelPtr, modelLen in
                    try UtterCoreBridge.withUTF8(key) { keyPtr, keyLen in
                        try UtterCoreBridge.withUTF8(languageValue) { langPtr, langLen in
                            try UtterCoreBridge.withBytes(encodedHints) { hintsPtr, hintsLen in
                                try UtterCoreBridge.callBytes(initialCapacity: initialCapacity) { outPtr, outLen, outHandle, outStatus in
                                    utter_openrouter_build_transcription_body(
                                        audioPtr, audioLen,
                                        formatPtr, formatLen,
                                        modelPtr, modelLen,
                                        keyPtr, keyLen,
                                        hasLanguage, hasLanguage ? langPtr : nil, hasLanguage ? langLen : 0,
                                        hasHints, hasHints ? hintsPtr : nil, hasHints ? hintsLen : 0,
                                        outPtr, outLen, outHandle, outStatus
                                    )
                                }
                            }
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
        var request = URLRequest(url: try OpenRouterEndpoint.url("https://openrouter.ai/api/v1/audio/transcriptions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("Bearer \(sanitizedKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    static func decode(_ data: Data, status: Int) throws -> String {
        let code = Int32(clamping: status)
        return try UtterCoreBridge.withData(data) { ptr, len in
            try UtterCoreBridge.callString(initialCapacity: max(512, len)) { outPtr, outLen, outHandle, outStatus in
                utter_openrouter_decode_transcription(code, ptr, len, outPtr, outLen, outHandle, outStatus)
            }
        }
    }

    static func validate(_ status: Int, data: Data) throws {
        let code = Int32(clamping: status)
        _ = try UtterCoreBridge.withData(data) { ptr, len in
            try UtterCoreBridge.callBytes(initialCapacity: 256) { outPtr, outLen, outHandle, outStatus in
                utter_openrouter_validate_transcription_status(code, ptr, len, outPtr, outLen, outHandle, outStatus)
            }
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
            let status = Int32(clamping: (response as? HTTPURLResponse)?.statusCode ?? 0)
            let encoded = try UtterCoreBridge.withData(data) { ptr, len in
                try UtterCoreBridge.callBytes(initialCapacity: max(4096, len / 4)) { outPtr, outLen, outHandle, outStatus in
                    utter_openrouter_decode_stt_models(status, ptr, len, outPtr, outLen, outHandle, outStatus)
                }
            }
            return UtterCoreBridge.decodeSttModels(encoded)
        }.value
    }
}
