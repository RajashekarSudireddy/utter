import Foundation
import Testing
import os
@testable import Utter

private final class CleanupCatalogProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let valid = request.url?.absoluteString == "https://openrouter.ai/api/v1/models" && request.httpMethod == "GET"
        let response = HTTPURLResponse(url: request.url!, statusCode: valid ? 200 : 400, httpVersion: nil, headerFields: nil)!
        let data = Data(#"{"data":[{"id":"z/chat","name":"Zulu","architecture":{"output_modalities":["text"]}},{"id":"a/audio","name":"Audio","architecture":{"output_modalities":["audio"]}},{"id":"a/chat","name":"Alpha","architecture":{"output_modalities":["text","image"]}}]}"#.utf8)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class STTCatalogProtocol: URLProtocol {
    static let timeouts = OSAllocatedUnfairLock(initialState: [TimeInterval]())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let timeout = request.timeoutInterval
        Self.timeouts.withLock { $0.append(timeout) }
        let valid = request.url?.absoluteString == "https://openrouter.ai/api/v1/models?output_modalities=transcription" && request.httpMethod == "GET"
        let response = HTTPURLResponse(url: request.url!, statusCode: valid ? 200 : 400, httpVersion: nil, headerFields: nil)!
        let data = Data(#"{"data":[{"id":"z/stt","name":"zulu"},{"id":"a/stt","name":"Beta"},{"id":"b/stt","name":"alpha"}]}"#.utf8)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor struct OpenRouterCatalogTests {
    @Test func fetchesTextOutputModelsAndSortsByName() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CleanupCatalogProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let models = try await OpenRouterCleanupEngine.models(session: session)
        #expect(models.map(\.id) == ["a/chat", "z/chat"])
    }

    @Test func fetchesSTTModelsWithShortTimeoutAndCaseInsensitiveSort() async throws {
        STTCatalogProtocol.timeouts.withLock { $0.removeAll() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [STTCatalogProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let models = try await OpenRouterTranscriptionEngine.models(session: session)
        #expect(models.map(\.name) == ["alpha", "Beta", "zulu"])
        #expect(STTCatalogProtocol.timeouts.withLock { $0.first } == 10)
    }
}

struct CleanupModelClassificationTests {
    @Test(arguments: ["openrouter/free", "meta-llama/llama:free", "qwen/qwen3-thinking", "deepseek/deepseek-r1", "openai/o3-mini", "vendor/reasoning-model"])
    func warnsForSlowModels(id: String) {
        let model = CleanupChatModel(id: id, name: id, architecture: nil)
        #expect(model.isSlowForDictation)
        #expect(model.pickerLabel.contains("slow, not recommended for dictation"))
    }

    @Test(arguments: CleanupChatModel.recommendedIDs + ["vendor/plain-chat"])
    func fastModelsHaveNoWarning(id: String) {
        #expect(!CleanupChatModel(id: id, name: id, architecture: nil).isSlowForDictation)
    }

    @Test func catalogMetadataDetectsReasoningWithoutNameHint() throws {
        let model = try JSONDecoder().decode(CleanupChatModel.self, from: Data(#"{"id":"vendor/opaque","name":"Opaque","supported_parameters":["reasoning"],"reasoning":{"mandatory":true}}"#.utf8))
        #expect(model.isSlowForDictation)
    }
}

private final class PrewarmProtocol: URLProtocol {
    static let requests = OSAllocatedUnfairLock(initialState: [URLRequest]())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let request = request
        Self.requests.withLock { $0.append(request) }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor struct PrewarmTests {
    @Test func prewarmUsesInjectedSessionAndSendsNoKeyOrTranscript() async throws {
        PrewarmProtocol.requests.withLock { $0.removeAll() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PrewarmProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let name = "utter-prewarm-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let engine = OpenRouterTranscriptionEngine(settings: AppSettings(defaults: defaults),
                                                   apiKeyStore: APIKeyStore(storage: FakeAPIKeyStorage()), session: session)
        engine.prewarm()
        for _ in 0..<1000 {
            if PrewarmProtocol.requests.withLock({ !$0.isEmpty }) { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let request = try #require(PrewarmProtocol.requests.withLock { $0.first })
        #expect(request.httpMethod == "HEAD")
        #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/models")
        #expect(request.httpBody == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    }
}
