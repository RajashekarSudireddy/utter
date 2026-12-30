import Foundation

struct DictionaryReplacer {
    struct Rule: Sendable {
        let term: String
        let replacement: String
    }

    /// Precompiled Unicode-aware case-insensitive Trie for single-pass O(N) replacement.
    struct Compiled: Sendable {
        private enum TrieKey: Hashable, Sendable {
            case scalar(UInt32)
            case cluster(String)
        }

        private struct PreparedRule: Sendable {
            let rank: Int
            let term: String
            let replacement: String
            let startsSpaceless: Bool
            let endsSpaceless: Bool
            let allowsURL: Bool
            let allowsEmail: Bool
        }

        private struct TrieNode: Sendable {
            var children: [TrieKey: Int] = [:]
            var terminalRules: [Int] = []
        }

        private let rules: [PreparedRule]
        private let nodes: [TrieNode]
        private let rootASCII: [Int] // 128-entry direct dispatch table for ASCII root keys (-1 = no child)

        var isEmpty: Bool { rules.isEmpty }

        init(rules rawRules: [Rule]) {
            let prepared = rawRules.enumerated().compactMap { offset, rule -> (offset: Int, term: String, replacement: String)? in
                let term = rule.term.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
                guard !term.isEmpty else { return nil }
                return (offset, term, rule.replacement)
            }.sorted {
                if $0.term.count != $1.term.count { return $0.term.count > $1.term.count }
                return $0.offset < $1.offset
            }

            var compiledRules: [PreparedRule] = []
            compiledRules.reserveCapacity(prepared.count)
            var trieNodes: [TrieNode] = [TrieNode()]
            var asciiRoot = [Int](repeating: -1, count: 128)

            for (rank, entry) in prepared.enumerated() {
                guard let firstChar = entry.term.first, let lastChar = entry.term.last else { continue }
                let ruleIndex = compiledRules.count
                compiledRules.append(PreparedRule(
                    rank: rank,
                    term: entry.term,
                    replacement: entry.replacement,
                    startsSpaceless: DictionaryReplacer.isSpacelessCharacter(firstChar),
                    endsSpaceless: DictionaryReplacer.isSpacelessCharacter(lastChar),
                    allowsURL: entry.term.contains("://"),
                    allowsEmail: entry.term.contains("@")
                ))

                var nodeIndex = 0
                var isFirst = true
                for character in entry.term {
                    let key = Self.canonicalKey(for: character)
                    if isFirst, case .scalar(let code) = key, code < 128 {
                        let next = asciiRoot[Int(code)]
                        if next >= 0 {
                            nodeIndex = next
                        } else {
                            let newIndex = trieNodes.count
                            trieNodes.append(TrieNode())
                            asciiRoot[Int(code)] = newIndex
                            trieNodes[0].children[key] = newIndex
                            nodeIndex = newIndex
                        }
                    } else if let next = trieNodes[nodeIndex].children[key] {
                        nodeIndex = next
                    } else {
                        let newIndex = trieNodes.count
                        trieNodes.append(TrieNode())
                        trieNodes[nodeIndex].children[key] = newIndex
                        nodeIndex = newIndex
                    }
                    isFirst = false
                }
                trieNodes[nodeIndex].terminalRules.append(ruleIndex)
            }

            self.rules = compiledRules
            self.nodes = trieNodes
            self.rootASCII = asciiRoot
        }

        func replace(_ text: String) -> String {
            guard !rules.isEmpty, !text.isEmpty else { return text }

            // Collect canonical keys and exact String.Index boundaries in one O(N) pass.
            var keys: [TrieKey] = []
            var positions: [String.Index] = []
            let estimatedCount = text.utf8.count
            keys.reserveCapacity(estimatedCount)
            positions.reserveCapacity(estimatedCount + 1)

            if !text.utf8.contains(where: { $0 >= 0x80 }) {
                let utf8 = text.utf8
                var index = utf8.startIndex
                let end = utf8.endIndex
                while index < end {
                    let byte = utf8[index]
                    positions.append(index)
                    let next = utf8.index(after: index)
                    if byte == 0x0D, next < end, utf8[next] == 0x0A {
                        // Treat CRLF as one grapheme-cluster whitespace unit.
                        keys.append(.scalar(0x20))
                        index = utf8.index(after: next)
                        continue
                    }
                    keys.append(.scalar(Self.foldedASCII(byte)))
                    index = next
                }
                positions.append(end)
            } else {
                let utf8 = text.utf8
                var index = text.startIndex
                let end = text.endIndex
                while index < end {
                    positions.append(index)
                    let byte = utf8[index]
                    if byte < 0x80 {
                        let nextByteIndex = utf8.index(after: index)
                        if nextByteIndex == end {
                            keys.append(.scalar(Self.foldedASCII(byte)))
                            index = end
                            continue
                        }
                        let nextByte = utf8[nextByteIndex]
                        if nextByte < 0x80 {
                            if byte == 0x0D && nextByte == 0x0A {
                                keys.append(.scalar(0x20))
                                index = utf8.index(after: nextByteIndex)
                            } else {
                                keys.append(.scalar(Self.foldedASCII(byte)))
                                index = nextByteIndex
                            }
                            continue
                        }
                    }
                    keys.append(Self.canonicalKey(for: text[index]))
                    index = text.index(after: index)
                }
                positions.append(end)
            }

            // Lazily compute protected URL and email spans only when the text contains their markers.
            var urlSpans: [Range<String.Index>]?
            var emailSpans: [Range<String.Index>]?

            struct Candidate {
                let rank: Int
                let startUnit: Int
                let endUnit: Int
                let range: Range<String.Index>
                let replacement: String
            }

            var candidates: [Candidate] = []
            let unitCount = keys.count

            for start in 0..<unitCount {
                let firstNode: Int
                switch keys[start] {
                case .scalar(let code) where code < 128:
                    firstNode = rootASCII[Int(code)]
                case let key:
                    firstNode = nodes[0].children[key] ?? -1
                }
                guard firstNode >= 0 else { continue }

                var nodeIndex = firstNode
                var end = start + 1
                while true {
                    let terminals = nodes[nodeIndex].terminalRules
                    if !terminals.isEmpty {
                        let range = positions[start]..<positions[end]
                        for ruleIndex in terminals {
                            let rule = rules[ruleIndex]
                            if !rule.allowsURL {
                                if urlSpans == nil {
                                    urlSpans = text.contains("://")
                                        ? DictionaryReplacer.protectedURLRanges(in: text)
                                        : []
                                }
                                if let spans = urlSpans, !spans.isEmpty,
                                   Self.intersectsSorted(spans, range) {
                                    continue
                                }
                            }
                            if !rule.allowsEmail {
                                if emailSpans == nil {
                                    emailSpans = text.contains("@")
                                        ? DictionaryReplacer.protectedEmailRanges(in: text)
                                        : []
                                }
                                if let spans = emailSpans, !spans.isEmpty,
                                   Self.intersectsSorted(spans, range) {
                                    continue
                                }
                            }
                            guard DictionaryReplacer.hasValidBoundaries(
                                in: text,
                                range: range,
                                term: rule.term,
                                startsSpaceless: rule.startsSpaceless,
                                endsSpaceless: rule.endsSpaceless
                            ) else { continue }
                            candidates.append(Candidate(
                                rank: rule.rank,
                                startUnit: start,
                                endUnit: end,
                                range: range,
                                replacement: rule.replacement
                            ))
                        }
                    }
                    guard end < unitCount, let nextNode = nodes[nodeIndex].children[keys[end]] else { break }
                    nodeIndex = nextNode
                    end += 1
                }
            }

            guard !candidates.isEmpty else { return text }

            // Sort in exact priority order: longest term first, ties by dictionary order, then left-to-right.
            candidates.sort {
                if $0.rank != $1.rank { return $0.rank < $1.rank }
                return $0.startUnit < $1.startUnit
            }

            // Select non-overlapping matches using O(log C) binary search on accepted unit ranges.
            var selected: [Candidate] = []
            selected.reserveCapacity(candidates.count)
            for candidate in candidates {
                var lo = 0
                var hi = selected.count
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    if selected[mid].endUnit <= candidate.startUnit {
                        lo = mid + 1
                    } else {
                        hi = mid
                    }
                }
                if lo < selected.count, selected[lo].startUnit < candidate.endUnit {
                    continue
                }
                selected.insert(candidate, at: lo)
            }

            // Build output in a single forward pass with zero NSString bridging.
            var result = ""
            result.reserveCapacity(text.utf8.count)
            var cursor = text.startIndex
            for match in selected {
                result.append(contentsOf: text[cursor..<match.range.lowerBound])
                result.append(match.replacement)
                cursor = match.range.upperBound
            }
            result.append(contentsOf: text[cursor..<text.endIndex])
            return result
        }

        @inline(__always)
        private static func foldedASCII(_ byte: UInt8) -> UInt32 {
            if byte >= 0x41 && byte <= 0x5A { return UInt32(byte + 32) } // A-Z -> a-z
            if byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x20 { return 0x20 }
            return UInt32(byte)
        }

        private static func canonicalKey(for character: Character) -> TrieKey {
            if let ascii = character.asciiValue {
                return .scalar(foldedASCII(ascii))
            }
            if character == "\u{2019}" || character == "\u{2018}" {
                return .scalar(0x27)
            }
            if character.isWhitespace {
                return .scalar(0x20)
            }
            let normalized = String(character).precomposedStringWithCanonicalMapping.lowercased()
            let scalars = normalized.unicodeScalars
            if scalars.count == 1, let only = scalars.first {
                return .scalar(only.value)
            }
            return .cluster(normalized)
        }

        private static func intersectsSorted(
            _ spans: [Range<String.Index>],
            _ target: Range<String.Index>
        ) -> Bool {
            var lo = 0
            var hi = spans.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if spans[mid].upperBound <= target.lowerBound {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            return lo < spans.count && spans[lo].lowerBound < target.upperBound
        }
    }

    private static let urlRegex = try! NSRegularExpression(
        pattern: "(?i)(?:https?|ftp|file)://[^\\s<>\"]+",
        options: []
    )
    private static let emailRegex = try! NSRegularExpression(
        pattern: "(?<![\\p{L}\\p{M}\\p{N}._%+-])[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}(?![\\p{L}\\p{M}\\p{N}_-])",
        options: []
    )
    private static let urlTrailingPunctuation = CharacterSet(charactersIn: ".,;:!?)]}'")

    static func compile(_ rules: [Rule]) -> Compiled {
        Compiled(rules: rules)
    }

    /// Longest match wins; ties use dictionary order. Replacements never feed into other rules.
    static func replace(_ text: String, rules: [Rule]) -> String {
        guard !rules.isEmpty, !text.isEmpty else { return text }
        return Compiled(rules: rules).replace(text)
    }

    fileprivate static func hasValidBoundaries(in text: String,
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
            if nextScalar == "." {
                let afterNextIndex = scalars.index(after: upper)
                if afterNextIndex < scalars.endIndex, isWordScalar(scalars[afterNextIndex]) {
                    return false
                }
            } else if nextScalar == ":" {
                let afterNextIndex = scalars.index(after: upper)
                if afterNextIndex < scalars.endIndex {
                    let nextNextScalar = scalars[afterNextIndex]
                    if isWordScalar(nextNextScalar) || nextNextScalar == "/" || nextNextScalar == ":" {
                        return false
                    }
                }
            }
        }

        return true
    }

    private static func isCombiningScalar(_ scalar: UnicodeScalar) -> Bool {
        if scalar.isASCII { return false }
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark:
            return true
        default:
            return scalar.properties.isJoinControl
        }
    }

    private static func isWordScalar(_ scalar: UnicodeScalar) -> Bool {
        if scalar.isASCII {
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x5F
        }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .nonspacingMark, .spacingMark, .enclosingMark,
             .decimalNumber, .letterNumber, .otherNumber:
            return true
        default:
            return false
        }
    }

    fileprivate static func isSpacelessCharacter(_ character: Character) -> Bool {
        if character.isASCII { return false }
        return character.unicodeScalars.contains(where: isSpacelessScalar)
    }

    private static func isSpacelessScalar(_ scalar: UnicodeScalar) -> Bool {
        if scalar.value < 0x0E00 { return false }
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

    fileprivate static func protectedURLRanges(in text: String) -> [Range<String.Index>] {
        let fullRange = NSRange(text.startIndex..., in: text)
        let nsString = text as NSString
        return urlRegex.matches(in: text, range: fullRange).compactMap { match in
            var span = match.range
            var opens = -1
            var closes = -1
            while span.length > 0 {
                let lastChar = nsString.character(at: span.location + span.length - 1)
                guard let scalar = UnicodeScalar(lastChar), urlTrailingPunctuation.contains(scalar) else { break }
                if scalar == ")" {
                    if opens < 0 {
                        opens = 0
                        closes = 0
                        for offset in 0..<span.length {
                            let c = nsString.character(at: span.location + offset)
                            if c == 40 { opens += 1 }
                            else if c == 41 { closes += 1 }
                        }
                    }
                    if closes <= opens { break }
                    closes -= 1
                }
                span.length -= 1
            }
            return span.length > 0 ? Range(span, in: text) : nil
        }
    }

    fileprivate static func protectedEmailRanges(in text: String) -> [Range<String.Index>] {
        let fullRange = NSRange(text.startIndex..., in: text)
        return emailRegex.matches(in: text, range: fullRange).compactMap { Range($0.range, in: text) }
    }
}
