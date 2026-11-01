import Foundation
import Testing
@testable import Utter

struct OpenRouterTests {
    @Test func requestUsesDocumentedJSONAndProviderPrompt() throws {
        let audio = Data([0, 1, 2, 255])
        let request = try OpenRouterRequestBuilder.transcription(audio: audio, format: "wav", model: "openai/gpt-4o-mini-transcribe", key: "secret", hints: ["Utter", "SwiftData"])
        #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/audio/transcriptions")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let input = try #require(body["input_audio"] as? [String: String])
        #expect(input["data"] == audio.base64EncodedString())
        #expect(input["format"] == "wav")
        #expect(body["model"] as? String == "openai/gpt-4o-mini-transcribe")
        let provider = try #require(body["provider"] as? [String: Any])
        let options = try #require(provider["options"] as? [String: [String: String]])
        #expect(options["openai"]?["prompt"] == "Expected vocabulary: Utter, SwiftData")
        #expect(body["prompt"] == nil)
        #expect(body["language"] == nil)
    }
    @Test func absentHintsAreOmitted() throws {
        let request = try OpenRouterRequestBuilder.transcription(audio: Data(), format: "wav", model: "other/model", key: "key", hints: nil)
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["provider"] == nil)
    }
    @Test func languageIsSentAlongsideProviderHintsWithoutUnsupportedRouting() throws {
        let request = try OpenRouterRequestBuilder.transcription(audio: Data(), format: "wav",
            model: "openai/gpt-4o-mini-transcribe", key: "key", hints: ["Utter"], language: "en")
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["language"] as? String == "en")
        let provider = try #require(body["provider"] as? [String: Any])
        #expect(provider["options"] != nil)
        #expect(provider["sort"] == nil)
        #expect(body["stream"] == nil)
    }
    @Test func noKeyHasActionableError() {
        #expect(throws: (any Error).self) {
            try OpenRouterRequestBuilder.transcription(audio: Data(), format: "wav", model: "model", key: "  ", hints: nil)
        }
    }
    @Test func decoderIgnoresOptionalUsage() throws {
        #expect(try OpenRouterRequestBuilder.decode(Data(#"{"text":"Hello","usage":{"seconds":1}}"#.utf8), status: 200) == "Hello")
        #expect(throws: (any Error).self) { try OpenRouterRequestBuilder.decode(Data("{}".utf8), status: 200) }
    }
    @Test(arguments: [401, 402, 408, 500, 504]) func statusErrorsAreClear(status: Int) {
        do {
            _ = try OpenRouterRequestBuilder.decode(Data(#"{"error":{"message":"Provider returned 400"}}"#.utf8), status: status)
            Issue.record("Expected HTTP failure")
        } catch {
            let message = error.localizedDescription
            #expect(!message.isEmpty)
            if status == 401 { #expect(message == "OpenRouter rejected the API key. Update it in Settings.") }
            if status == 402 { #expect(message == "OpenRouter is out of credits. Add credits to your account.") }
            if status == 408 || status == 504 { #expect(message == "Transcription timed out. Try a shorter recording.") }
        }
    }

    @Test(arguments: [400, 413, 429, 500]) func includesProviderErrorMessage(status: Int) {
        do {
            _ = try OpenRouterRequestBuilder.decode(Data(#"{"error":{"message":"Provider returned 400","code":400}}"#.utf8), status: status)
            Issue.record("Expected HTTP failure")
        } catch {
            #expect(error.localizedDescription == "OpenRouter request failed (HTTP \(status)): Provider returned 400")
        }
    }

    @Test(arguments: ["", "not JSON", "{}", #"{"error":{}}"#, #"{"error":{"message":" \n"}}"#])
    func fallsBackForMissingErrorMessage(json: String) {
        do {
            _ = try OpenRouterRequestBuilder.decode(Data(json.utf8), status: 400)
            Issue.record("Expected HTTP failure")
        } catch {
            #expect(error.localizedDescription == "OpenRouter request failed (HTTP 400). Try again.")
        }
    }
}
