import Foundation

/// Preserve dictionary order while keeping vocabulary prompts small for both STT and cleanup.
enum DictionaryHints {
    static let maxCount = 50
    static let maxTermLength = 64
    static let maxTotalLength = 1024

    static func bounded(_ terms: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        var length = 0
        for term in terms {
            let term = String(term.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxTermLength))
            guard !term.isEmpty, seen.insert(term.lowercased()).inserted else { continue }
            let cost = term.count + (result.isEmpty ? 0 : 2)
            guard length + cost <= maxTotalLength else { continue }
            result.append(term); length += cost
            if result.count == maxCount { break }
        }
        return result
    }
}
