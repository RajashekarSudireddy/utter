import Foundation
import Testing
@testable import Utter

struct DictionaryTests {
    @Test func replacementsUseWholeWordsAndIgnoreCase() {
        let rules: [DictionaryReplacer.Rule] = [.init(term: "jon smyth", replacement: "Jon Smith")]
        #expect(DictionaryReplacer.replace("JON SMYTH, jon smyth! (Jon Smyth).", rules: rules) == "Jon Smith, Jon Smith! (Jon Smith).")
        #expect(DictionaryReplacer.replace("jon smythish xjon smyth jon smyth_1 jon smyth2", rules: rules) == "jon smythish xjon smyth jon smyth_1 jon smyth2")
    }

    @Test func punctuationAndUnicodeBoundariesAreLiteral() {
        let rules: [DictionaryReplacer.Rule] = [.init(term: "C++", replacement: "$swift\\"), .init(term: "café", replacement: "coffee")]
        #expect(DictionaryReplacer.replace("C++: café; CAFÉ. caféine écafé", rules: rules) == "$swift\\: coffee; coffee. caféine écafé")
        #expect(DictionaryReplacer.replace("XC++ C++x", rules: rules) == "XC++ C++x")
    }

    @Test func matchesCanonicalEquivalentsAndCurlyApostrophes() {
        let nfcRule: [DictionaryReplacer.Rule] = [.init(term: "  caf\u{00E9}  ", replacement: "coffee")]
        let nfdText = "Un cafe\u{0301}, CAFE\u{0301}! cafe\u{0301}ine e\u{0301}cafe\u{0301}"
        #expect(DictionaryReplacer.replace(nfdText, rules: nfcRule) == "Un coffee, coffee! cafe\u{0301}ine e\u{0301}cafe\u{0301}")

        let nfdRule: [DictionaryReplacer.Rule] = [.init(term: "cafe\u{0301}", replacement: "espresso")]
        #expect(DictionaryReplacer.replace("Un caf\u{00E9}.", rules: nfdRule) == "Un espresso.")

        // Unaccented term must not split NFD base character from its combining mark.
        let plainRule: [DictionaryReplacer.Rule] = [.init(term: "cafe", replacement: "diner")]
        #expect(DictionaryReplacer.replace("cafe\u{0301} vs cafe", rules: plainRule) == "cafe\u{0301} vs diner")

        let straightApostrophe: [DictionaryReplacer.Rule] = [.init(term: "don't", replacement: "do not")]
        #expect(DictionaryReplacer.replace("Don’t worry, don't panic.", rules: straightApostrophe) == "do not worry, do not panic.")

        let curlyApostrophe: [DictionaryReplacer.Rule] = [.init(term: "don’t", replacement: "do not")]
        #expect(DictionaryReplacer.replace("Don't worry, don’t panic.", rules: curlyApostrophe) == "do not worry, do not panic.")
    }

    @Test func supportsCJKJapaneseAndThaiBoundaries() {
        let rules: [DictionaryReplacer.Rule] = [
            .init(term: "Utter", replacement: "UtterApp"),
            .init(term: "东京", replacement: "東京都"),
            .init(term: "アプリ", replacement: "アプリケーション"),
            .init(term: "กรุงเทพ", replacement: "กรุงเทพมหานคร")
        ]
        #expect(DictionaryReplacer.replace("我喜欢Utter应用，明年去东京旅行。", rules: rules) == "我喜欢UtterApp应用，明年去東京都旅行。")
        #expect(DictionaryReplacer.replace("このUtterアプリを使う", rules: rules) == "このUtterAppアプリケーションを使う")
        #expect(DictionaryReplacer.replace("ใช้Utterที่กรุงเทพวันนี้", rules: rules) == "ใช้UtterAppที่กรุงเทพมหานครวันนี้")
    }

    @Test func protectsURLsEmailsFilePathsExtensionsCLIFlagsAndJoinedTokens() {
        let rules: [DictionaryReplacer.Rule] = [
            .init(term: "utter", replacement: "UtterApp"),
            .init(term: ".env", replacement: "DOTENV")
        ]
        let codeAndLinks = "Visit https://utter.com and https://example.com/docs?q=utter#utter, email dev@utter.io, edit src/utter.swift or utter.json or .utter or .env.local, pass --utter-mode / -utter / my-utter / utter-mode, then say utter and check .env."
        let expected = "Visit https://utter.com and https://example.com/docs?q=utter#utter, email dev@utter.io, edit src/utter.swift or utter.json or .utter or .env.local, pass --utter-mode / -utter / my-utter / utter-mode, then say UtterApp and check DOTENV."
        #expect(DictionaryReplacer.replace(codeAndLinks, rules: rules) == expected)

        // Explicit rules containing -, ., /, @, or :// still match whole tokens cleanly.
        let explicitRules: [DictionaryReplacer.Rule] = [
            .init(term: "--utter-mode", replacement: "--mode=utter"),
            .init(term: "src/utter.swift", replacement: "Utter/App.swift"),
            .init(term: "https://utter.com", replacement: "https://utter.app"),
            .init(term: "dev@utter.io", replacement: "team@utter.app")
        ]
        let explicitInput = "Run --utter-mode (not --utter-mode-v2) on src/utter.swift (not old/src/utter.swift), see https://utter.com and dev@utter.io."
        let explicitExpected = "Run --mode=utter (not --utter-mode-v2) on Utter/App.swift (not old/src/utter.swift), see https://utter.app and team@utter.app."
        #expect(DictionaryReplacer.replace(explicitInput, rules: explicitRules) == explicitExpected)
    }

    @Test func overlappingTermsPreferLongestWithoutCascading() {
        let rules: [DictionaryReplacer.Rule] = [.init(term: "new", replacement: "old"), .init(term: "new york", replacement: "NYC"),
                                               .init(term: "NYC", replacement: "city"), .init(term: "NEW", replacement: "duplicate")]
        #expect(DictionaryReplacer.replace("New York, new! NYC", rules: rules) == "NYC, old! city")
        #expect(DictionaryReplacer.replace("New\nYork", rules: rules) == "NYC")
        #expect(DictionaryReplacer.replace("untouched", rules: []) == "untouched")
        #expect(DictionaryReplacer.replace("untouched", rules: [.init(term: " ", replacement: "bad")]) == "untouched")
    }

    @Test func overlappingPhrasesAtDifferentOffsetsPreferLongest() {
        let rules: [DictionaryReplacer.Rule] = [.init(term: "new york", replacement: "NY"),
                                               .init(term: "york city", replacement: "YC"),
                                               .init(term: "YC", replacement: "city")]
        #expect(DictionaryReplacer.replace("new york city", rules: rules) == "new YC")
        #expect(DictionaryReplacer.replace("NEW YORK CITY", rules: rules.reversed()) == "NEW YC")
    }

    @Test func equalLengthOverlapsUseDictionaryOrder() {
        let rules: [DictionaryReplacer.Rule] = [.init(term: "b c", replacement: "BC"), .init(term: "a b", replacement: "AB")]
        #expect(DictionaryReplacer.replace("a b c", rules: rules) == "a BC")
        #expect(DictionaryReplacer.replace("a b c", rules: rules.reversed()) == "AB c")
    }

    @Test func keepsOverlappingOccurrencesUntilHigherPriorityMatchesAreSelected() {
        let rules: [DictionaryReplacer.Rule] = [.init(term: "head a", replacement: "H"), .init(term: "a a", replacement: "X")]
        #expect(DictionaryReplacer.replace("head a a a", rules: rules) == "H X")
        #expect(DictionaryReplacer.replace("a a a", rules: [rules[1]]) == "X a")
    }

    @Test func hintsPreserveOrderTrimDeduplicateAndCapCount() {
        let terms = ["  Utter  ", "", "utter", "SwiftData"] + (0..<100).map { "term\($0)" }
        let hints = DictionaryHints.bounded(terms)
        #expect(hints.count == DictionaryHints.maxCount)
        #expect(Array(hints.prefix(4)) == ["Utter", "SwiftData", "term0", "term1"])
    }

    @Test func hintsCapTermAndTotalLengthAndTrimCleanlyOnTruncation() {
        let terms = (0..<100).map { "\($0)" + String(repeating: "é", count: 100) }
        let hints = DictionaryHints.bounded(terms)
        #expect(hints.allSatisfy { $0.count <= DictionaryHints.maxTermLength })
        #expect(hints.joined(separator: ", ").count <= DictionaryHints.maxTotalLength)
        #expect(hints.count < DictionaryHints.maxCount)
        #expect(hints.first == "0" + String(repeating: "é", count: 63))

        let phrase = "International Business Machines Corporation Subsidiary Engineering Division"
        let truncatedPhrase = DictionaryHints.bounded([phrase])
        #expect(truncatedPhrase == ["International Business Machines Corporation Subsidiary"])
        #expect(truncatedPhrase.first?.last?.isWhitespace == false)
    }

    @Test func requestAlsoBoundsDirectCallerHints() throws {
        let terms = (0..<100).map { "\($0)" + String(repeating: "x", count: 100) }
        let request = try OpenRouterRequestBuilder.transcription(audio: Data(), format: "wav", model: "openai/test", key: "key", hints: terms)
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let provider = try #require(body["provider"] as? [String: Any])
        let options = try #require(provider["options"] as? [String: [String: String]])
        #expect(options["openai"]?["prompt"] == OpenRouterRequestBuilder.englishPrompt + " Expected vocabulary: " + DictionaryHints.bounded(terms).joined(separator: ", "))
    }

    @MainActor @Test func dictionaryViewResolvesSelectionOnlyWithinFilteredEntries() {
        let first = DictionaryEntry(term: "Utter", replacement: "UtterApp")
        let second = DictionaryEntry(term: "jon smyth", replacement: "Jon Smith")
        let all = [first, second]

        let initialFiltered = DictionaryView.matching(all, query: "")
        #expect(DictionaryView.resolvedSelection(selectedID: first.id, in: initialFiltered)?.id == first.id)

        let unmatchedFiltered = DictionaryView.matching(all, query: "Python")
        #expect(unmatchedFiltered.isEmpty)
        #expect(DictionaryView.resolvedSelection(selectedID: first.id, in: unmatchedFiltered) == nil)
    }
}
