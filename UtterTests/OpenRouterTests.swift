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
        #expect(options["openai"]?["prompt"] == OpenRouterRequestBuilder.englishPrompt + " Expected vocabulary: Utter, SwiftData")
        #expect(body["prompt"] == nil)
        #expect(body["language"] == nil)
    }
    @Test func absentHintsAreOmittedForUnsupportedProviderAndSentAsEnglishPromptForOpenAI() throws {
        let request = try OpenRouterRequestBuilder.transcription(audio: Data(), format: "wav", model: "other/model", key: "key", hints: nil)
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["provider"] == nil)

        let openAIRequest = try OpenRouterRequestBuilder.transcription(
            audio: Data(),
            format: "wav",
            model: "openai/gpt-4o-mini-transcribe",
            key: "key",
            hints: nil
        )
        let openAIData = try #require(openAIRequest.httpBody)
        let openAIBody = try #require(JSONSerialization.jsonObject(with: openAIData) as? [String: Any])
        let provider = try #require(openAIBody["provider"] as? [String: Any])
        let options = try #require(provider["options"] as? [String: [String: String]])
        #expect(options["openai"]?["prompt"] == OpenRouterRequestBuilder.englishPrompt)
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
    @Test func trimsModelAndLanguageAndStripsEmbeddedKeyNewlines() throws {
        let request = try OpenRouterRequestBuilder.transcription(
            audio: Data([1, 2]),
            format: "wav",
            model: "  openai/gpt-4o-mini-transcribe \n",
            key: " sk-or-\r\nsecret\nkey ",
            hints: ["Utter"],
            language: " en \n"
        )
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-or-secretkey")
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["model"] as? String == "openai/gpt-4o-mini-transcribe")
        #expect(body["language"] as? String == "en")
        let provider = try #require(body["provider"] as? [String: Any])
        let options = try #require(provider["options"] as? [String: [String: String]])
        #expect(options["openai"]?["prompt"] == OpenRouterRequestBuilder.englishPrompt + " Expected vocabulary: Utter")
    }
    @Test func noKeyOrModelHasActionablePermanentError() {
        do {
            _ = try OpenRouterRequestBuilder.transcription(audio: Data(), format: "wav", model: "model", key: " \r\n ", hints: nil)
            Issue.record("Expected missing key error")
        } catch {
            #expect((error as? UtterError)?.isPermanent == true)
        }
        do {
            _ = try OpenRouterRequestBuilder.transcription(audio: Data(), format: "wav", model: " \n ", key: "key", hints: nil)
            Issue.record("Expected missing model error")
        } catch {
            #expect((error as? UtterError)?.isPermanent == true)
        }
    }
    @Test func decoderIgnoresOptionalUsageAndSurfacesHTTP200ErrorPayload() throws {
        #expect(try OpenRouterRequestBuilder.decode(Data(#"{"text":"Hello","usage":{"seconds":1}}"#.utf8), status: 200) == "Hello")
        #expect(throws: (any Error).self) { try OpenRouterRequestBuilder.decode(Data("{}".utf8), status: 200) }
        do {
            _ = try OpenRouterRequestBuilder.decode(Data(#"{"error":{"message":"Audio file is too short","code":"audio_too_short"}}"#.utf8), status: 200)
            Issue.record("Expected HTTP 200 error payload to throw")
        } catch {
            #expect(error.localizedDescription == "OpenRouter request failed: Audio file is too short")
        }
    }
    @Test(arguments: [401, 402, 403, 408, 500, 504]) func statusErrorsAreClearAndClassifyPermanentFailures(status: Int) {
        do {
            _ = try OpenRouterRequestBuilder.decode(Data(#"{"error":{"message":"Provider returned 400"}}"#.utf8), status: status)
            Issue.record("Expected HTTP failure")
        } catch {
            let message = error.localizedDescription
            #expect(!message.isEmpty)
            let isPermanent = (error as? UtterError)?.isPermanent == true
            #expect(isPermanent == [401, 402, 403].contains(status))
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
