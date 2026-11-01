import Foundation
import Testing
@testable import Utter

final class FakeAPIKeyStorage: APIKeyStorage {
    var key = "test-key"
    var reads = 0
    var failRead = false
    var failSave = false
    func read() throws -> String {
        reads += 1
        if failRead { throw UtterError.message("Cannot read key file.") }
        return key
    }
    func save(_ key: String) throws {
        if failSave { throw UtterError.message("Cannot save key file.") }
        self.key = key
    }
}

private final class APIKeyRequestProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let authorization = request.value(forHTTPHeaderField: "Authorization") ?? ""
        let body: [String: Any] = request.url?.path.hasSuffix("transcriptions") == true
            ? ["text": authorization]
            : ["choices": [["message": ["content": authorization], "finish_reason": "stop"]]]
        let data = try! JSONSerialization.data(withJSONObject: body)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}

struct FileAPIKeyStorageTests {
    @Test func roundTripAndReplacementHavePrivatePermissions() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        let storage = FileAPIKeyStorage(applicationSupportDirectory: support)
        #expect(storage.fileURL == support.appendingPathComponent("com.rajashekar.utter/openrouter-key"))
        #expect(try storage.read().isEmpty)
        try storage.save("  first-key\n")
        #expect(try String(contentsOf: storage.fileURL, encoding: .utf8) == "first-key")
        #expect(try storage.read() == "first-key")
        let manager = FileManager.default
        let directory = storage.fileURL.deletingLastPathComponent()
        let original = try manager.attributesOfItem(atPath: storage.fileURL.path)
        #expect(original[.posixPermissions] as? Int == 0o600)
        #expect(try manager.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int == 0o700)
        // Replacing an existing file also repairs permissions and publishes a new inode.
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: storage.fileURL.path)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        try storage.save(" replacement-key ")
        let replaced = try manager.attributesOfItem(atPath: storage.fileURL.path)
        #expect(try storage.read() == "replacement-key")
        #expect(replaced[.posixPermissions] as? Int == 0o600)
        #expect(replaced[.systemFileNumber] as? UInt64 != original[.systemFileNumber] as? UInt64)
        #expect(try manager.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int == 0o700)
        #expect(try manager.contentsOfDirectory(atPath: directory.path) == ["openrouter-key"])
    }

    @Test func emptyDeletesAndMissingDeleteIsHarmless() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        let storage = FileAPIKeyStorage(applicationSupportDirectory: support)
        try storage.save("")
        try storage.save("key")
        try storage.save(" \n\t ")
        #expect(!FileManager.default.fileExists(atPath: storage.fileURL.path))
        #expect(try storage.read().isEmpty)
        try storage.save("")
    }

    @Test func readsTrimWhitespaceAndRejectInvalidData() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        let storage = FileAPIKeyStorage(applicationSupportDirectory: support)
        try storage.save("key")
        try Data(" \nexternal-key\t".utf8).write(to: storage.fileURL)
        #expect(try storage.read() == "external-key")
        try Data([0xff]).write(to: storage.fileURL)
        #expect(throws: (any Error).self) { try storage.read() }
    }
}

@MainActor struct APIKeyCacheTests {
    @Test func multipleDictationsUseOneReadAndSaveRemoveUpdateBothEngines() async throws {
        let storage = FakeAPIKeyStorage()
        let cache = APIKeyStore(storage: storage)
        #expect(storage.reads == 1)
        let name = "utter-key-cache-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [APIKeyRequestProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let transcription = OpenRouterTranscriptionEngine(settings: settings, apiKeyStore: cache, session: session)
        let cleanup = OpenRouterCleanupEngine(settings: settings.cleanup, apiKeyStore: cache, session: session)
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        try Data([0, 1]).write(to: audio)
        defer { try? FileManager.default.removeItem(at: audio) }
        let context = DictationContext(bundleID: nil, appName: "Test", processID: 1)
        storage.key = "external-change-must-not-be-read"
        for _ in 0..<3 {
            #expect(try await transcription.transcribe(audioURL: audio, hints: nil) == "Bearer test-key")
            #expect(try await transcription.transcribe(audio: Data([0, 1]), hints: nil) == "Bearer test-key")
            #expect(try await cleanup.clean("raw", context: context) == "Bearer test-key")
        }
        try cache.save("  replacement-key\n")
        #expect(storage.key == "replacement-key")
        #expect(try await transcription.transcribe(audioURL: audio, hints: nil) == "Bearer replacement-key")
        #expect(try await cleanup.clean("raw", context: context) == "Bearer replacement-key")
        try cache.save(" \n")
        #expect(storage.key.isEmpty)
        do {
            _ = try await transcription.transcribe(audioURL: audio, hints: nil)
            Issue.record("Expected missing key")
        } catch { #expect(error.localizedDescription == "Add your OpenRouter API key in Settings.") }
        do {
            _ = try await cleanup.clean("raw", context: context)
            Issue.record("Expected missing key")
        } catch { #expect(error.localizedDescription == "Add your OpenRouter API key in Settings.") }
        #expect(storage.reads == 1)
    }

    @Test func failedSavePreservesCacheAndReadFailureCanRecoverBySaving() throws {
        let storage = FakeAPIKeyStorage()
        storage.failRead = true
        let cache = APIKeyStore(storage: storage)
        #expect(throws: (any Error).self) { try cache.read() }
        #expect(throws: (any Error).self) { try cache.read() }
        #expect(storage.reads == 1)
        try cache.save("replacement")
        #expect(try cache.read() == "replacement")
        storage.failSave = true
        #expect(throws: (any Error).self) { try cache.save("") }
        #expect(try cache.read() == "replacement")
        #expect(storage.reads == 1)
    }
}
