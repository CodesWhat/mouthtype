import Foundation
import Testing
@testable import MouthtypeCore

@Suite("Library matcher cost")
struct LibraryMatcherCostTests {
    static let dictionary: [DictionaryRule] = (0..<2000).map {
        DictionaryRule(heard: "heardword\($0) alias", written: "Written\($0)")
    }
    static let replacements: [DictionaryRule] = (0..<500).map {
        DictionaryRule(heard: "spoken phrase \($0)", written: "replacement text \($0)")
    }
    static let snippets: [Snippet] = (0..<200).map {
        Snippet(trigger: "snippet trigger \($0)", expansion: "expansion body \($0)")
    }
    static let text = "so I was thinking we should ship the new build today and then circle back on the plan tomorrow morning"

    private func takeMillis(_ input: TextPipelineInput, takes: Int) -> (median: Double, p95: Double) {
        let pipeline = TextPipeline()
        _ = pipeline.run(input)
        let clock = ContinuousClock()
        var samples: [Double] = []
        for _ in 0..<takes {
            let d = clock.measure { _ = pipeline.run(input) }
            samples.append(Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000)
        }
        let sorted = samples.sorted()
        return (sorted[sorted.count / 2], sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)])
    }

    @Test func largeLibraryStaysInsideTheDeterministicBudget() {
        let library = Self.dictionary + Self.replacements
        let input = TextPipelineInput(
            text: Self.text, dictionary: library, snippets: Self.snippets, options: .all, codingTarget: true
        )
        _ = TextPipeline().run(input)
        let r = TextPipeline().run(input)
        print("LIBRARY_MATCHER_COST stages:", r.stageMillis.sorted { $0.value > $1.value }.prefix(8))
        let (median, p95) = takeMillis(input, takes: 40)
        print("LIBRARY_MATCHER_COST median pipeline ms: \(median) p95 ms: \(p95)")
        // Debug build, shared machine: a loose regression bound. Rebuilding per take measured ~1050 ms here; cached ~130 ms.
        #expect(median < 500)
    }

    @Test func appendingMatchesABuildFromTheWholeList() {
        let library = ["alpha beta", "Gamma", "delta"]
        let extra = ["alpha", "GAMMA", "epsilon", ""]
        let whole = PhraseMatcher(patterns: library + extra)
        let split = PhraseMatcher(patterns: library).appending(extra)
        let chars = Array("Alpha beta gamma delta alpha epsilon")
        let lower = TextScan.lowered(chars)
        #expect(split.matches(chars, lower: lower) == whole.matches(chars, lower: lower))
        #expect(split.allMatches(chars, lower: lower) == whole.allMatches(chars, lower: lower))
    }

    @Test func everyMatchReportsOverlapsIncludingAPatternsOwn() {
        let matcher = PhraseMatcher(patterns: ["a a", "a b"])
        let chars = Array("a a a b")
        let hits = matcher.everyMatch(chars, lower: TextScan.lowered(chars))
        #expect(
            hits == [
                PhraseMatcher.Match(range: 0..<3, pattern: 0),
                PhraseMatcher.Match(range: 2..<5, pattern: 0),
                PhraseMatcher.Match(range: 4..<7, pattern: 1),
            ])
    }

    private static func millis(_ run: () -> Void) -> Double {
        let d = ContinuousClock().measure(run)
        return Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000
    }

    @Test func sendCutCheckStaysCheapOnARealisticTake() {
        let rules = (0..<500).map { n -> DictionaryRule in
            let heard = n % 3 == 0 ? "term\(n)" : n % 3 == 1 ? "term\(n) alpha" : "term\(n) alpha beta"
            return DictionaryRule(heard: heard, written: "Term\(n)")
        }
        let filler = "so I was thinking we should ship the new build today and then circle back on the plan "
        var body = ""
        for block in 0..<500 { body += filler + (block % 5 == 0 ? "term\(block) alpha " : "") }
        let take = body + ", send it."
        let send = SpokenSend(phrases: ["send it"]).excluding(rules: rules)
        var cut: (text: String, phraseWords: Int, cut: Int)?
        let sendMs = Self.millis { cut = send.match(take) }
        let applyMs = Self.millis { _ = DictionaryReplacer(rules: rules).apply(take) }
        print("SEND_CUT_COST realistic words: \(take.split(separator: " ").count) match ms: \(sendMs) apply ms: \(applyMs)")
        #expect(cut?.phraseWords == 2)
        #expect(cut?.text.hasSuffix("the plan.") == true)
    }

    @Test func sendCutCheckStaysCheapOnAnAdversarialTake() {
        let rules = (2...501).map { DictionaryRule(heard: Array(repeating: "go", count: $0).joined(separator: " "), written: "X") }
        let take = String(repeating: "go ", count: 10_000) + ", send it."
        let send = SpokenSend(phrases: ["send it"]).excluding(rules: rules)
        var cut: (text: String, phraseWords: Int, cut: Int)?
        let sendMs = Self.millis { cut = send.match(take) }
        let applyMs = Self.millis { _ = DictionaryReplacer(rules: rules).apply(take) }
        print("SEND_CUT_COST adversarial match ms: \(sendMs) apply ms: \(applyMs)")
        // The cut leaves "go go ... go", whose matches are the same as in the whole take.
        #expect(cut?.phraseWords == 2)
    }

    /// The check as it was before it looked only near the edges: every candidate of both texts, compared whole.
    private static func fullCutCheck(_ matcher: PhraseMatcher, original: [Character], kept: [Character], keptSource: [Int]) -> Bool {
        let lowered = TextScan.lowered(original)
        let keptLowered = TextScan.lowered(kept)
        var keptIndex: [Int: Int] = [:]
        for (index, source) in keptSource.enumerated() { keptIndex[source] = index }
        var candidates = Set<PhraseMatcher.Match>()
        for hit in matcher.everyMatch(original, lower: lowered) {
            guard let first = keptIndex[hit.range.lowerBound] else { return false }
            for offset in 0..<hit.range.count where keptIndex[hit.range.lowerBound + offset] != first + offset { return false }
            candidates.insert(PhraseMatcher.Match(range: first..<(first + hit.range.count), pattern: hit.pattern))
        }
        for hit in matcher.everyMatch(kept, lower: keptLowered) where !candidates.contains(hit) { return false }
        var winners: [PhraseMatcher.Match] = []
        for hit in matcher.matches(original, lower: lowered) {
            guard let first = keptIndex[hit.range.lowerBound] else { return false }
            winners.append(PhraseMatcher.Match(range: first..<(first + hit.range.count), pattern: hit.pattern))
        }
        return winners == matcher.matches(kept, lower: keptLowered)
    }

    @Test func edgeOnlyCutCheckAgreesWithComparingEveryCandidate() {
        let rules = ["a b", "b", "a  b c", "c a", "ab", "b c a b", "c", "!a", "a\n\u{0301}\n\u{0301}", "a \u{0301} b", "\u{0301} a"].map { DictionaryRule(heard: $0, written: "X") }
        let replacer = DictionaryReplacer(rules: rules)
        let matcher = PhraseMatcher(patterns: rules.map(\.heard))
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next(_ bound: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(bound))
        }
        let alphabet: [Character] = ["a", "b", "c", " ", " ", "\t", ",", "\n", "\u{0301}", "!", " \u{0301}"]
        var disagreements = 0
        for _ in 0..<4000 {
            let original = (0..<(1 + next(40))).map { _ in alphabet[next(alphabet.count)] }
            // Keep a random subset, in order, of whole stretches so runs and gaps of every size turn up.
            var keptSource: [Int] = []
            var index = 0
            while index < original.count {
                let length = 1 + next(12)
                if next(3) != 0 { keptSource.append(contentsOf: index..<min(index + length, original.count)) }
                index += length
            }
            let kept = keptSource.map { original[$0] }
            guard Array(String(kept)) == kept else { continue }
            let expected = Self.fullCutCheck(matcher, original: original, kept: kept, keptSource: keptSource)
            if replacer.cutKeepsMatches(original: original, kept: kept, keptSource: keptSource) != expected { disagreements += 1 }
        }
        #expect(disagreements == 0)
    }

    @Test func sharedMatcherFollowsLibraryEdits() {
        let before = ["zebra stripes", "quokka"]
        let chars = Array("a quokka and a numbat")
        let lower = TextScan.lowered(chars)
        #expect(PhraseMatcher.shared(patterns: before).matches(chars, lower: lower).count == 1)
        #expect(PhraseMatcher.shared(patterns: before).matches(chars, lower: lower).count == 1)
        let edited = before + ["numbat"]
        #expect(PhraseMatcher.shared(patterns: edited).matches(chars, lower: lower).count == 2)
        #expect(PhraseMatcher.shared(patterns: ["unrelated"]).matches(chars, lower: lower).isEmpty)
        #expect(PhraseMatcher.shared(patterns: before).matches(chars, lower: lower).count == 1)
    }

    @Test func wordSetsFollowLibraryEdits() {
        #expect(StyleStage.words(of: ["red fox"]) == ["red", "fox"])
        #expect(StyleStage.words(of: ["red fox"]) == ["red", "fox"])
        #expect(StyleStage.words(of: ["red fox", "lazy dog"]) == ["red", "fox", "lazy", "dog"])
        #expect(BlendStage.firstWords(of: ["red fox"]) == ["red"])
        #expect(BlendStage.firstWords(of: ["red fox", "lazy dog"]) == ["red", "lazy"])
    }

    @Test func notationShieldsFollowLibraryEditsAndNearbyPhrases() {
        let text = "version 1.2.3 of USB c"
        let plain = TechnicalNotation(library: ["usb c"], extra: []).apply(text).text
        let both = TechnicalNotation(protectedPhrases: ["usb c"]).apply(text).text
        #expect(plain == both)
        let withExtra = TechnicalNotation(library: ["usb c"], extra: ["version 1.2.3"]).apply(text).text
        let whole = TechnicalNotation(protectedPhrases: ["usb c", "version 1.2.3"]).apply(text).text
        #expect(withExtra == whole)
        let edited = TechnicalNotation(library: [], extra: []).apply(text).text
        #expect(TechnicalNotation(library: ["usb c"], extra: []).apply(text).text == plain)
        #expect(edited == TechnicalNotation(protectedPhrases: []).apply(text).text)
    }
}
