import Foundation

/// Preserve dictionary order while keeping vocabulary prompts small for both STT and cleanup.
enum DictionaryHints {
    static let maxCount = 50
    static let maxTermLength = 64
    static let maxTotalLength = 1024

    static func bounded(_ terms: [String]) -> [String] {
        guard !terms.isEmpty else { return [] }
        let encoded = UtterCoreBridge.encodeStringList(terms)
        let data = try? UtterCoreBridge.withBytes(encoded) { ptr, len in
            try UtterCoreBridge.callBytes(
                initialCapacity: min(4096, max(256, encoded.count))
            ) { outPtr, outLen, outHandle, outStatus in
                utter_dictionary_bounded_hints(ptr, len, outPtr, outLen, outHandle, outStatus)
            }
        }
        return data.map(UtterCoreBridge.decodeStringList) ?? []
    }
}
