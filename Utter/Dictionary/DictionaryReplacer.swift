import Foundation

struct DictionaryReplacer {
    struct Rule: Sendable {
        let term: String
        let replacement: String
    }

    /// Longest match wins; ties use dictionary order. Replacements never feed into other rules.
    static func replace(_ text: String, rules: [Rule]) -> String {
        let preparedRules = rules.enumerated().compactMap { offset, rule -> (offset: Int, term: String, replacement: String)? in
            let term = rule.term.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
            guard !term.isEmpty else { return nil }
            return (offset, term, rule.replacement)
        }.sorted {
            if $0.term.count != $1.term.count { return $0.term.count > $1.term.count }
            return $0.offset < $1.offset
        }
        guard !preparedRules.isEmpty, !text.isEmpty else { return text }

        let fullRange = NSRange(text.startIndex..., in: text)
        let urlSpans = protectedURLRanges(in: text, range: fullRange)
        let emailSpans = protectedEmailRanges(in: text, range: fullRange)

        var candidates: [(range: NSRange, replacement: String)] = []
        for rule in preparedRules {
            guard let firstChar = rule.term.first,
                  let lastChar = rule.term.last,
                  let pattern = buildPattern(for: rule.term),
                  let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            let startsSpaceless = isSpacelessCharacter(firstChar)
            let endsSpaceless = isSpacelessCharacter(lastChar)
            let allowsURL = rule.term.contains("://")
            let allowsEmail = rule.term.contains("@")

            for match in regex.matches(in: text, range: fullRange) {
                let matchRange = match.range(at: 1)
                guard matchRange.location != NSNotFound,
                      matchRange.length > 0,
                      let swiftRange = Range(matchRange, in: text) else { continue }
                if !allowsURL, urlSpans.contains(where: { NSIntersectionRange($0, matchRange).length > 0 }) { continue }
                if !allowsEmail, emailSpans.contains(where: { NSIntersectionRange($0, matchRange).length > 0 }) { continue }
                guard hasValidBoundaries(in: text,
                                         range: swiftRange,
                                         term: rule.term,
                                         startsSpaceless: startsSpaceless,
                                         endsSpaceless: endsSpaceless) else { continue }
                candidates.append((range: matchRange, replacement: rule.replacement))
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

    private static func buildPattern(for term: String) -> String? {
        guard !term.isEmpty else { return nil }
        var body = ""
        for character in term {
            if character == "'" || character == "\u{2019}" || character == "\u{2018}" {
                body += "['\u{2019}\u{2018}]"
            } else if character.isWhitespace {
                body += "[\\p{Z}\\t\\r\\n]"
            } else {
                let nfc = String(character).precomposedStringWithCanonicalMapping
                let nfd = String(character).decomposedStringWithCanonicalMapping
                if nfc.unicodeScalars.elementsEqual(nfd.unicodeScalars) {
                    body += NSRegularExpression.escapedPattern(for: nfc)
                } else {
                    body += "(?:\(NSRegularExpression.escapedPattern(for: nfc))|\(NSRegularExpression.escapedPattern(for: nfd)))"
                }
            }
        }
        // Positive lookahead keeps overlapping occurrences of the same term available as candidates.
        return "(?=(\(body)))"
    }

    private static func hasValidBoundaries(in text: String,
                                           range: Range<String.Index>,
                                           term: String,
                                           startsSpaceless: Bool,
                                           endsSpaceless: Bool) -> Bool {
        let scalars = text.unicodeScalars
        let lower = range.lowerBound.samePosition(in: scalars) ?? scalars.startIndex
        let upper = range.upperBound.samePosition(in: scalars) ?? scalars.endIndex

        let prevIndex = lower > scalars.startIndex ? scalars.index(before: lower) : nil
        let prevScalar = prevIndex.map { scalars[$0] }
        let nextScalar = upper < scalars.endIndex ? scalars[upper] : nil

        // Never split a base scalar from a trailing combining mark or joiner.
        if let nextScalar, isCombiningScalar(nextScalar) {
            return false
        }

        if let prevScalar {
            if !startsSpaceless, isWordScalar(prevScalar), !isSpacelessScalar(prevScalar) {
                return false
            }
            if prevScalar == "-" || prevScalar == "/" || prevScalar == "\\" || prevScalar == "@" {
                return false
            }
            if prevScalar == ".", let prevIndex {
                if prevIndex > scalars.startIndex {
                    let prevPrev = scalars[scalars.index(before: prevIndex)]
                    if isWordScalar(prevPrev) {
                        return false
                    }
                    if prevPrev != ".", !term.hasPrefix(".") {
                        return false
                    }
                } else if !term.hasPrefix(".") {
                    return false
                }
            }
            if prevScalar == ":", let prevIndex, prevIndex > scalars.startIndex {
                let prevPrev = scalars[scalars.index(before: prevIndex)]
                if isWordScalar(prevPrev) || prevPrev == ":" {
                    return false
                }
            }
        }

        if let nextScalar {
            if !endsSpaceless, isWordScalar(nextScalar), !isSpacelessScalar(nextScalar) {
                return false
            }
            if nextScalar == "-" || nextScalar == "/" || nextScalar == "\\" || nextScalar == "@" {
                return false
            }
            let afterNextIndex = scalars.index(after: upper)
            let nextNextScalar = afterNextIndex < scalars.endIndex ? scalars[afterNextIndex] : nil
            if nextScalar == ".", let nextNextScalar, isWordScalar(nextNextScalar) {
                return false
            }
            if nextScalar == ":", let nextNextScalar,
               isWordScalar(nextNextScalar) || nextNextScalar == "/" || nextNextScalar == ":" {
                return false
            }
        }

        return true
    }

    private static func isCombiningScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark:
            return true
        default:
            return scalar.properties.isJoinControl
        }
    }

    private static func isWordScalar(_ scalar: UnicodeScalar) -> Bool {
        if scalar == "_" { return true }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .nonspacingMark, .spacingMark, .enclosingMark,
             .decimalNumber, .letterNumber, .otherNumber:
            return true
        default:
            return false
        }
    }

    private static func isSpacelessCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.contains(where: isSpacelessScalar)
    }

    private static func isSpacelessScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x0E00...0x0E7F, // Thai
             0x0E80...0x0EFF, // Lao
             0x1000...0x109F, // Myanmar
             0x1780...0x17FF, // Khmer
             0x3040...0x309F, // Hiragana
             0x30A0...0x30FF, // Katakana
             0x31F0...0x31FF, // Katakana Phonetic Extensions
             0x3400...0x4DBF, // CJK Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0xFF65...0xFF9F, // Halfwidth Katakana
             0x20000...0x2CEAF,
             0x2EBE0...0x2EE5F,
             0x30000...0x323AF:
            return true
        default:
            return false
        }
    }

    private static func protectedURLRanges(in text: String, range: NSRange) -> [NSRange] {
        guard let regex = try? NSRegularExpression(pattern: "(?i)(?:https?|ftp|file)://[^\\s<>\"]+", options: []) else {
            return []
        }
        let nsString = text as NSString
        let trailingPunctuation = CharacterSet(charactersIn: ".,;:!?)]}'")
        return regex.matches(in: text, range: range).compactMap { match in
            var span = match.range
            while span.length > 0 {
                let lastChar = nsString.character(at: span.location + span.length - 1)
                guard let scalar = UnicodeScalar(lastChar), trailingPunctuation.contains(scalar) else { break }
                if scalar == ")" {
                    let current = nsString.substring(with: span)
                    let opens = current.filter { $0 == "(" }.count
                    let closes = current.filter { $0 == ")" }.count
                    if closes <= opens { break }
                }
                span.length -= 1
            }
            return span.length > 0 ? span : nil
        }
    }

    private static func protectedEmailRanges(in text: String, range: NSRange) -> [NSRange] {
        let pattern = "(?<![\\p{L}\\p{M}\\p{N}._%+-])[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}(?![\\p{L}\\p{M}\\p{N}_-])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
        return regex.matches(in: text, range: range).map(\.range)
    }
}
