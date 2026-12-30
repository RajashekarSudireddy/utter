import Foundation

struct CleanupPromptBuilder {
    let tone: TonePreset
    let hints: [String]

    var systemPrompt: String {
        let code = UtterCoreBridge.toneCode(tone)
        return UtterCoreBridge.callStringOrFallback(fallback: "", initialCapacity: 2560) { outPtr, outLen, outHandle, outStatus in
            utter_cleanup_system_prompt(code, outPtr, outLen, outHandle, outStatus)
        }
    }

    /// Stable user-prompt prefix for on-device KV-cache prewarming before the transcript arrives.
    var promptPrefix: String {
        let encodedHints = UtterCoreBridge.encodeStringList(hints)
        return UtterCoreBridge.withBytes(encodedHints) { hintsPtr, hintsLen in
            UtterCoreBridge.callStringOrFallback(
                fallback: "",
                initialCapacity: max(512, encodedHints.count + 256)
            ) { outPtr, outLen, outHandle, outStatus in
                utter_cleanup_prompt_prefix(hintsPtr, hintsLen, outPtr, outLen, outHandle, outStatus)
            }
        }
    }

    func userPrompt(for transcript: String) -> String {
        let encodedHints = UtterCoreBridge.encodeStringList(hints)
        return UtterCoreBridge.withUTF8(transcript) { textPtr, textLen in
            UtterCoreBridge.withBytes(encodedHints) { hintsPtr, hintsLen in
                UtterCoreBridge.callStringOrFallback(
                    fallback: transcript,
                    initialCapacity: max(1024, textLen + encodedHints.count + 1024)
                ) { outPtr, outLen, outHandle, outStatus in
                    utter_cleanup_user_prompt(textPtr, textLen, hintsPtr, hintsLen, outPtr, outLen, outHandle, outStatus)
                }
            }
        }
    }

    static func sanitizeOutput(_ text: String) -> String {
        UtterCoreBridge.withUTF8(text) { ptr, len in
            UtterCoreBridge.callStringOrFallback(
                fallback: text,
                initialCapacity: max(512, len)
            ) { outPtr, outLen, outHandle, outStatus in
                utter_cleanup_sanitize_output(ptr, len, outPtr, outLen, outHandle, outStatus)
            }
        }
    }
}
