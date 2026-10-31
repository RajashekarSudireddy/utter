import Foundation

struct DictionaryReplacer {
    struct Rule {
        let term: String
        let replacement: String
    }

    /// Longest match wins; ties use dictionary order. Replacements never feed into other rules.
    static func replace(_ text: String, rules: [Rule]) -> String {
        let rules = rules.enumerated()
            .filter { !$0.element.term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted {
                if $0.element.term.count != $1.element.term.count { return $0.element.term.count > $1.element.term.count }
                return $0.offset < $1.offset
            }.map(\.element)
        guard !rules.isEmpty else { return text }
        var candidates: [(range: NSRange, replacement: String)] = []
        for rule in rules {
            // Lookahead also keeps overlapping occurrences of the same term as candidates.
            let pattern = "(?=(?<![\\p{L}\\p{M}\\p{N}_])(" + NSRegularExpression.escapedPattern(for: rule.term) + ")(?![\\p{L}\\p{M}\\p{N}_]))"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            candidates += regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map {
                (range: $0.range(at: 1), replacement: rule.replacement)
            }
        }
        var selected: [(range: NSRange, replacement: String)] = []
        for candidate in candidates {
            if !selected.contains(where: { NSIntersectionRange($0.range, candidate.range).length > 0 }) {
                selected.append(candidate)
            }
        }
        let result = NSMutableString(string: text)
        for match in selected.sorted(by: { $0.range.location > $1.range.location }) {
            result.replaceCharacters(in: match.range, with: match.replacement)
        }
        return result as String
    }
}
