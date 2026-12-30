import Foundation

/// Preserve dictionary order while keeping vocabulary prompts small for both STT and cleanup.
enum DictionaryHints {
    static let maxCount = 50
    static let maxTermLength = 64
    static let maxTotalLength = 1024

    static func bounded(_ terms: [String]) -> [String] {
        var result: [String] = []
        result.reserveCapacity(min(terms.count, maxCount))
        var seen: Set<String> = []
        seen.reserveCapacity(min(terms.count, maxCount))
        var length = 0
        for rawTerm in terms {
            let term = truncate(rawTerm)
            guard !term.isEmpty else { continue }
            let key = term.utf8.contains(where: { $0 >= 0x80 })
                ? term.precomposedStringWithCanonicalMapping.lowercased()
                : term.lowercased()
            guard seen.insert(key).inserted else { continue }
            let cost = term.count + (result.isEmpty ? 0 : 2)
            guard length + cost <= maxTotalLength else { continue }
            result.append(term)
            length += cost
            if result.count == maxCount { break }
        }
        return result
    }

    private static func truncate(_ raw: String) -> String {
        let collapsed = raw
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard collapsed.count > maxTermLength else { return collapsed }
        let prefix = collapsed.prefix(maxTermLength)
        if collapsed[prefix.endIndex].isWhitespace {
            return prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let lastSpace = prefix.lastIndex(where: \.isWhitespace) {
            let wordBounded = prefix[..<lastSpace].trimmingCharacters(in: .whitespacesAndNewlines)
            if !wordBounded.isEmpty { return wordBounded }
        }
        return prefix.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
