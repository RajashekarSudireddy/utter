import Foundation
import Testing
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

@MainActor struct OpenRouterCatalogTests {
    @Test func fetchesTextOutputModelsAndSortsByName() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CleanupCatalogProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let models = try await OpenRouterCleanupEngine.models(session: session)
        #expect(models.map(\.id) == ["a/chat", "z/chat"])
    }
}
