import Foundation
import Testing
@testable import Utter

private final class KeyTestURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            #expect(request.httpMethod == "GET")
            #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/key")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"data":{"usage":2.5,"limit_remaining":7.5}}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

struct OpenRouterKeyTests {
    @Test func requestStripsEmbeddedNewlinesAndValidatesTransport() async throws {
        let request = try OpenRouterKeyTest.request(key: "  test-\r\nkey\t\n")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        #expect(request.httpBody == nil)
        #expect(request.timeoutInterval == 15)
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [KeyTestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let info = try await OpenRouterKeyTest.test(key: "test-\nkey", session: session)
        #expect(info.usage == 2.5)
        #expect(info.limitRemaining == 7.5)
        #expect(info.message.contains("Remaining key limit"))
    }

    @Test func unlimitedKeyAndZeroCreditsDecode() throws {
        let unlimited = try OpenRouterKeyTest.decode(Data(#"{"data":{"usage":0,"limit_remaining":null}}"#.utf8), status: 200)
        #expect(unlimited.limitRemaining == nil)
        #expect(unlimited.message.contains("No key spending limit"))
        #expect(unlimited.message.contains("Check your account"))
        let empty = try OpenRouterKeyTest.decode(Data(#"{"data":{"usage":10,"limit_remaining":0}}"#.utf8), status: 200)
        #expect(empty.limitRemaining == 0)
    }

    @Test func rejectsEmptyKeyInvalidResponseAndHTTPFailures() {
        #expect(throws: (any Error).self) { try OpenRouterKeyTest.request(key: " \r\n\t ") }
        #expect(throws: (any Error).self) { try OpenRouterKeyTest.decode(Data("{}".utf8), status: 200) }
        #expect(throws: (any Error).self) { try OpenRouterKeyTest.decode(Data(#"{"data":{"usage":"invalid"}}"#.utf8), status: 200) }
        for status in [401, 402, 429, 500] {
            do {
                _ = try OpenRouterKeyTest.decode(Data(#"{"error":{"message":"Service unavailable"}}"#.utf8), status: status)
                Issue.record("Expected key error")
            } catch {
                #expect(!error.localizedDescription.isEmpty)
                if status == 401 { #expect(error.localizedDescription.contains("rejected the API key")) }
            }
        }
    }

    @MainActor @Test func commitKeyDraftAutoSavesTypedDraftWithoutClobberingSavedKey() throws {
        let storage = FakeAPIKeyStorage()
        storage.key = ""
        let store = APIKeyStore(storage: storage)
        #expect(!store.hasKey)

        var draft = "  sk-or-v1-draft\nkey  "
        try OpenRouterKeyView.commitKeyDraft(&draft, to: store)
        #expect(draft.isEmpty)
        #expect(try store.read() == "sk-or-v1-draftkey")
        #expect(store.hasKey)

        // Closing again with an empty draft leaves the saved key untouched.
        var emptyDraft = " \n "
        try OpenRouterKeyView.commitKeyDraft(&emptyDraft, to: store)
        #expect(try store.read() == "sk-or-v1-draftkey")

        // Save failure preserves the draft and throws so it is not silently discarded.
        storage.failSave = true
        var failingDraft = "sk-or-v1-new"
        #expect(throws: (any Error).self) { try OpenRouterKeyView.commitKeyDraft(&failingDraft, to: store) }
        #expect(failingDraft == "sk-or-v1-new")
    }
}
