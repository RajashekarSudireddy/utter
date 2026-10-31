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
        let alternatives = rules.map { "(" + NSRegularExpression.escapedPattern(for: $0.term) + ")" }.joined(separator: "|")
        let pattern = "(?<![\\p{L}\\p{M}\\p{N}_])(?:" + alternatives + ")(?![\\p{L}\\p{M}\\p{N}_])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return text }
        let result = NSMutableString(string: text)
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            if let index = rules.indices.first(where: { match.range(at: $0 + 1).location != NSNotFound }) {
                result.replaceCharacters(in: match.range, with: rules[index].replacement)
            }
        }
        return result as String
    }
}
