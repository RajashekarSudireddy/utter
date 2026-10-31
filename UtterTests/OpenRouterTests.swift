import Foundation
import Testing
@testable import Utter

struct OpenRouterTests {
    @Test func requestUsesDocumentedJSONAndProviderPrompt() throws {
        let audio = Data([0, 1, 2, 255])
        let request = try OpenRouterRequestBuilder.transcription(audio: audio, format: "m4a", model: "openai/gpt-4o-mini-transcribe", key: "secret", hints: ["Utter", "SwiftData"])
        #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/audio/transcriptions")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let input = try #require(body["input_audio"] as? [String: String])
        #expect(input["data"] == audio.base64EncodedString())
        #expect(input["format"] == "m4a")
        #expect(body["model"] as? String == "openai/gpt-4o-mini-transcribe")
        let provider = try #require(body["provider"] as? [String: Any])
        let options = try #require(provider["options"] as? [String: [String: String]])
        #expect(options["openai"]?["prompt"] == "Expected vocabulary: Utter, SwiftData")
        #expect(body["prompt"] == nil)
    }
    @Test func absentHintsAreOmitted() throws {
        let request = try OpenRouterRequestBuilder.transcription(audio: Data(), format: "m4a", model: "other/model", key: "key", hints: nil)
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["provider"] == nil)
    }
    @Test func noKeyHasActionableError() {
        #expect(throws: (any Error).self) {
            try OpenRouterRequestBuilder.transcription(audio: Data(), format: "m4a", model: "model", key: "  ", hints: nil)
        }
    }
    @Test func decoderIgnoresOptionalUsage() throws {
        #expect(try OpenRouterRequestBuilder.decode(Data(#"{"text":"Hello","usage":{"seconds":1}}"#.utf8), status: 200) == "Hello")
        #expect(throws: (any Error).self) { try OpenRouterRequestBuilder.decode(Data("{}".utf8), status: 200) }
    }
    @Test(arguments: [401, 402, 408, 500, 504]) func statusErrorsAreClear(status: Int) {
        do {
            _ = try OpenRouterRequestBuilder.decode(Data(), status: status)
            Issue.record("Expected HTTP failure")
        } catch {
            let message = error.localizedDescription
            #expect(!message.isEmpty)
            if status == 401 { #expect(message.contains("API key")) }
            if status == 402 { #expect(message.contains("credits")) }
            if status == 408 || status == 504 { #expect(message.contains("timed out")) }
        }
    }
}
