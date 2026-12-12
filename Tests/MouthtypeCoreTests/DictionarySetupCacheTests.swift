import Dispatch
import Foundation
import Testing
@testable import MouthtypeCore

@Suite struct DictionarySetupCacheTests {
    @Test func editingARuleChangesTheReplacement() {
        var rules = [DictionaryRule(heard: "cache probe alpha", written: "Alpha")]
        #expect(DictionaryReplacer(rules: rules).apply(to: "say cache probe alpha now") == "say Alpha now")
        rules[0].written = "ALPHA"
        #expect(DictionaryReplacer(rules: rules).apply(to: "say cache probe alpha now") == "say ALPHA now")
        rules[0].heard = "cache probe beta"
        #expect(DictionaryReplacer(rules: rules).apply(to: "say cache probe alpha now") == "say cache probe alpha now")
        #expect(DictionaryReplacer(rules: rules).apply(to: "say cache probe beta now") == "say ALPHA now")
    }

    @Test func addingAndRemovingRulesInvalidates() {
        let one = [DictionaryRule(heard: "cache probe gamma", written: "Gamma")]
        let two = one + [DictionaryRule(heard: "cache probe delta", written: "Delta")]
        #expect(DictionaryReplacer(rules: one).apply(to: "cache probe delta") == "cache probe delta")
        #expect(DictionaryReplacer(rules: two).apply(to: "cache probe delta") == "Delta")
        #expect(DictionaryReplacer(rules: one).apply(to: "cache probe delta") == "cache probe delta")
        #expect(DictionaryReplacer(rules: []).apply(to: "cache probe gamma") == "cache probe gamma")
    }

    @Test func vocabularyBiasFollowsEdits() {
        var rules = [DictionaryRule(heard: "cache probe eps", written: "Epsilon")]
        #expect(VocabularyBias.collect(from: rules).terms == ["Epsilon"])
        rules[0].written = "Eps2"
        #expect(VocabularyBias.collect(from: rules).terms == ["Eps2"])
        rules[0].starred = true
        rules.append(DictionaryRule(heard: "cache probe zeta", written: "Zeta", starred: true))
        #expect(VocabularyBias.collect(from: rules).terms == ["Eps2", "Zeta"])
        rules.swapAt(0, 1)
        #expect(VocabularyBias.collect(from: rules).terms == ["Zeta", "Eps2"])
    }

    @Test func cleanupVocabularyAndAliasChecksFollowEdits() {
        var rules = [DictionaryRule(heard: "cache probe eta", written: "Eta")]
        #expect(DictionaryReplacer(rules: rules).cleanupVocabulary().isEmpty)
        #expect(DictionaryReplacer.introducedAlias(input: "hello", output: "Eta", rules: rules) == "Eta")
        rules[0] = DictionaryRule(heard: "eta", written: "Eta")
        #expect(DictionaryReplacer(rules: rules).cleanupVocabulary() == ["Eta"])
        #expect(DictionaryReplacer.introducedAlias(input: "hello", output: "Eta", rules: rules) == nil)
        rules[0] = DictionaryRule(heard: "cache probe eta", written: "Eta")
        #expect(DictionaryReplacer.introducedAlias(input: "cache probe eta", output: "Eta", rules: rules) == nil)
        #expect(DictionaryReplacer.introducedAlias(input: "hello", output: "Eta", rules: rules) == "Eta")
    }

    private func rules(_ name: String) -> [DictionaryRule] {
        [DictionaryRule(heard: "cache probe \(name)", written: name)]
    }

    // Other suites build replacers in parallel and share the same four slots, so a cached setup can be evicted
    // between two calls here. Each cache test retries a bounded number of times and passes on one clean attempt;
    // a cache that is broken fails every attempt. Every lookup builds its rule array fresh, so a cache keyed on
    // array storage identity would miss.

    @Test func sameRulesShareOneSetup() {
        let shared = (0..<200).contains { _ in
            DictionarySetup.shared(for: rules("Shared")) === DictionarySetup.shared(for: rules("Shared"))
        }
        #expect(shared)
    }

    @Test func theLeastRecentlyUsedListIsTheOneEvicted() {
        let kept = (0..<200).contains { _ in
            let a = DictionarySetup.shared(for: rules("A"))
            let b = DictionarySetup.shared(for: rules("B"))
            for name in ["C", "D", "A", "E"] { _ = DictionarySetup.shared(for: rules(name)) }
            return DictionarySetup.shared(for: rules("A")) === a && DictionarySetup.shared(for: rules("B")) !== b
        }
        #expect(kept)
    }

    @Test func concurrentLookupsStaySafe() {
        let consistent = (0..<50).contains { _ in
            let seen = NSLock()
            nonisolated(unsafe) var byKey: [Int: [ObjectIdentifier]] = [:]
            DispatchQueue.concurrentPerform(iterations: 300) { i in
                let key = i % 3
                let setup = DictionarySetup.shared(for: rules("Race\(key)"))
                #expect(setup.source == rules("Race\(key)"))
                seen.lock()
                byKey[key, default: []].append(ObjectIdentifier(setup))
                seen.unlock()
            }
            return byKey.values.allSatisfy { Set($0).count == 1 }
        }
        #expect(consistent)
    }

    @Test func aRuleWithABlankHeardIsNotAnAlias() {
        let valid = DictionaryRule(heard: "vp probe", written: "Valid Probe")
        let blankHeard = [DictionaryRule(heard: "", written: "Blank Probe"), valid]
        #expect(DictionaryReplacer.introducedAlias(input: "hello", output: "Blank Probe", rules: blankHeard) == nil)
        #expect(DictionaryReplacer.introducedAlias(input: "hello", output: "Valid Probe", rules: blankHeard) == "Valid Probe")
        let blankBoth = [DictionaryRule(heard: "  ", written: "Spaced Probe"), valid]
        #expect(DictionaryReplacer.introducedAlias(input: "hello", output: "Spaced Probe", rules: blankBoth) == nil)
        #expect(DictionaryReplacer.introducedAlias(input: "hello", output: "Valid Probe", rules: blankBoth) == "Valid Probe")
    }

    @Test func ordinaryWordsHandlesNonAsciiAndPunctuation() {
        #expect(OrdinaryWords.isOrdinary("don\u{2019}t"))
        #expect(OrdinaryWords.isOrdinary("The Cat"))
        #expect(!OrdinaryWords.isOrdinary("win32"))
        #expect(!OrdinaryWords.isOrdinary("node.js"))
        #expect(!OrdinaryWords.isOrdinary("caf\u{00E9}"))
        #expect(!OrdinaryWords.isOrdinary("\u{00E9}\u{00E9}"))
    }
}
