import Foundation
import Testing
@testable import Utter

struct DictionaryTests {
    @Test func replacementsUseWholeWordsAndIgnoreCase() {
        let rules: [DictionaryReplacer.Rule] = [.init(term: "rajshekar", replacement: "Rajashekar")]
        #expect(DictionaryReplacer.replace("RAJSHEKAR, rajshekar! (Rajshekar).", rules: rules) == "Rajashekar, Rajashekar! (Rajashekar).")
        #expect(DictionaryReplacer.replace("rajshekarish xrajshekar rajshekar_1 rajshekar2", rules: rules) == "rajshekarish xrajshekar rajshekar_1 rajshekar2")
    }
    @Test func punctuationAndUnicodeBoundariesAreLiteral() {
        let rules: [DictionaryReplacer.Rule] = [.init(term: "C++", replacement: "$swift\\"), .init(term: "café", replacement: "coffee")]
        #expect(DictionaryReplacer.replace("C++: café; CAFÉ. caféine écafé", rules: rules) == "$swift\\: coffee; coffee. caféine écafé")
        #expect(DictionaryReplacer.replace("XC++ C++x", rules: rules) == "XC++ C++x")
    }
    @Test func overlappingTermsPreferLongestWithoutCascading() {
        let rules: [DictionaryReplacer.Rule] = [.init(term: "new", replacement: "old"), .init(term: "new york", replacement: "NYC"),
                                               .init(term: "NYC", replacement: "city"), .init(term: "NEW", replacement: "duplicate")]
        #expect(DictionaryReplacer.replace("New York, new! NYC", rules: rules) == "NYC, old! city")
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
    @Test func hintsCapTermAndTotalLength() {
        let terms = (0..<100).map { "\($0)" + String(repeating: "é", count: 100) }
        let hints = DictionaryHints.bounded(terms)
        #expect(hints.allSatisfy { $0.count <= DictionaryHints.maxTermLength })
        #expect(hints.joined(separator: ", ").count <= DictionaryHints.maxTotalLength)
        #expect(hints.count < DictionaryHints.maxCount)
        #expect(hints.first == "0" + String(repeating: "é", count: 63))
    }
    @Test func requestAlsoBoundsDirectCallerHints() throws {
        let terms = (0..<100).map { "\($0)" + String(repeating: "x", count: 100) }
        let request = try OpenRouterRequestBuilder.transcription(audio: Data(), format: "wav", model: "openai/test", key: "key", hints: terms)
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let provider = try #require(body["provider"] as? [String: Any])
        let options = try #require(provider["options"] as? [String: [String: String]])
        #expect(options["openai"]?["prompt"] == "Expected vocabulary: " + DictionaryHints.bounded(terms).joined(separator: ", "))
    }
}
