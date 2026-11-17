import Foundation
import Testing
@testable import Utter

struct OpenRouterCleanupTests {
    @Test func chatRequestUsesSelectedModelTrimsInputsAndProtectedPrompt() throws {
        let request = try OpenRouterCleanupRequestBuilder.request(text: "um hello", prompt: .init(tone: .casual, hints: ["Utter"]), model: "  custom/model \n", key: " test-\r\nkey ")
        #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
        #expect(request.httpMethod == "POST")
        #expect(request.timeoutInterval == 4)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["model"] as? String == "custom/model")
        #expect(body["temperature"] as? Double == 0)
        #expect(body["stream"] as? Bool == false)
        #expect((body["reasoning"] as? [String: Bool])?["enabled"] == false)
        #expect((body["provider"] as? [String: String])?["sort"] == "latency")
        #expect(body["max_tokens"] as? Int == (("um hello".utf8.count + 2) / 3) * 2 + 1_024)
        let messages = try #require(body["messages"] as? [[String: String]])
        #expect(messages.map { $0["role"] } == ["system", "user"])
        #expect(messages[0]["content"]?.contains(TonePreset.casual.instructions) == true)
        #expect(messages[1]["content"]?.contains("<UTTER_DATA_TRANSCRIPT>\num hello\n</UTTER_DATA_TRANSCRIPT>") == true)
    }

    @Test(arguments: ["openai/o3-mini", "deepseek/deepseek-r1", "qwen/qwq-32b", "qwen/qwen3-thinking"])
    func reasoningModelsGetExtraMaxTokensHeadroomWithoutDisablingMandatoryReasoning(model: String) throws {
        let request = try OpenRouterCleanupRequestBuilder.request(
            text: "um git status",
            prompt: .init(tone: .code, hints: []),
            model: model,
            key: "test-key"
        )
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["model"] as? String == model)
        #expect(body["reasoning"] == nil)
        #expect(body["temperature"] == nil)
        #expect(body["max_tokens"] as? Int == (("um git status".utf8.count + 2) / 3) * 2 + 2_048)
    }

    @Test func rejectsMissingKeyAndModel() {
        #expect(throws: (any Error).self) {
            try OpenRouterCleanupRequestBuilder.request(text: "hello", prompt: .init(tone: .neutral, hints: []), model: "model", key: "  ")
        }
        #expect(throws: (any Error).self) {
            try OpenRouterCleanupRequestBuilder.request(text: "hello", prompt: .init(tone: .neutral, hints: []), model: "", key: "key")
        }
    }

    @Test func decodesTextWithoutChangingCodeWhitespaceAndStripsEchoedDelimiters() throws {
        let data = Data(#"{"choices":[{"message":{"content":"  myVariable()\n"},"finish_reason":"stop"}]}"#.utf8)
        #expect(try OpenRouterCleanupRequestBuilder.decode(data, status: 200) == "  myVariable()\n")

        let echoed = Data(#"{"choices":[{"message":{"content":"<UTTER_DATA_TRANSCRIPT>\nHello world.\n</UTTER_DATA_TRANSCRIPT>"},"finish_reason":"stop"}]}"#.utf8)
        #expect(try OpenRouterCleanupRequestBuilder.decode(echoed, status: 200) == "Hello world.")

        do {
            _ = try OpenRouterCleanupRequestBuilder.decode(Data(#"{"error":{"message":"Provider overloaded"}}"#.utf8), status: 200)
            Issue.record("Expected HTTP 200 error payload to surface")
        } catch {
            #expect(error.localizedDescription == "OpenRouter cleanup failed: Provider overloaded")
        }
    }

    @Test(arguments: [
        #"{"choices":[{"message":{"content":""},"finish_reason":"stop"}]}"#,
        #"{"choices":[{"message":{"content":" \n"},"finish_reason":"stop"}]}"#,
        #"{"choices":[{"message":{"content":null},"finish_reason":"stop"}]}"#,
        #"{"choices":[{"message":{"content":"partial"},"finish_reason":"length"}]}"#,
        #"{"choices":[{"message":{"content":"refused"},"finish_reason":"content_filter"}]}"#,
        #"{"choices":[]}"#,
        #"{"error":{"message":"provider error"}}"#,
        "not JSON"
    ]) func rejectsIncompleteAndErrorResponses(json: String) {
        #expect(throws: (any Error).self) { try OpenRouterCleanupRequestBuilder.decode(Data(json.utf8), status: 200) }
    }

    @Test(arguments: [401, 402, 408, 429, 500, 504]) func rejectsHTTPError(status: Int) {
        do {
            _ = try OpenRouterCleanupRequestBuilder.decode(Data(#"{"error":{"message":"failure"}}"#.utf8), status: status)
            Issue.record("Expected HTTP failure")
        } catch {
            let message = error.localizedDescription
            if status == 401 { #expect(message == "OpenRouter rejected the API key. Update it in Settings.") }
            if status == 402 { #expect(message == "OpenRouter is out of credits.") }
            if status == 408 || status == 504 { #expect(message == "Cleanup timed out.") }
            if status == 429 || status == 500 { #expect(message == "OpenRouter cleanup failed (HTTP \(status)): failure") }
        }
    }

    @Test(arguments: ["", "not JSON", "{}", #"{"error":{}}"#, #"{"error":{"message":" \n"}}"#])
    func fallsBackForMissingErrorMessage(json: String) {
        do {
            _ = try OpenRouterCleanupRequestBuilder.decode(Data(json.utf8), status: 400)
            Issue.record("Expected HTTP failure")
        } catch {
            #expect(error.localizedDescription == "OpenRouter cleanup failed (HTTP 400).")
        }
    }
}
