import Foundation
import Testing
@testable import MouthtypeCore

@Suite struct SpokenToneTests {
    private let tone = SpokenTone()

    /// One rule per heard text, each written as something that shares no words with any phrase.
    private func heard(_ texts: String...) -> [DictionaryRule] {
        texts.map { DictionaryRule(heard: $0, written: "§") }
    }

    @Test(arguments: [
        ("Formal mode, see you at six.", StylePreset.formal, "see you at six."),
        ("casual mode, hey", StylePreset.casual, "hey"),
        ("Formal mode. Dear team", StylePreset.formal, "Dear team"),
        ("Casual mode! Hi", StylePreset.casual, "Hi"),
        ("Very casual mode: see you at six", StylePreset.veryCasual, "see you at six"),
        ("FORMAL MODE. See you at six", StylePreset.formal, "See you at six"),
        ("  Casual Mode,   running late", StylePreset.casual, "running late"),
        ("Very\u{00A0}casual\tmode, hey", StylePreset.veryCasual, "hey"),
    ])
    func cutsALeadingPhraseAndNamesItsTone(_ input: String, _ preset: StylePreset, _ text: String) {
        let match = tone.match(input)
        #expect(match?.preset == preset)
        #expect(match?.text == text)
    }

    @Test(arguments: [
        "Casual Friday is fun",
        "Casual mode is my favorite setting.",
        "Formal mode of address is common",
        "casual mode see you at six",
        "I'm in formal mode now",
        "Say casual mode, then talk",
        "Formal modes are fine",
        "Casualmode hello",
        "Very mode casual hello",
        "Mode casual hello",
        "casual, mode hello",
        "- casual mode hello",
        "excited mode hello",
        "casual",
        "",
    ])
    func ignoresAPhraseThatIsNotTheStart(_ text: String) {
        #expect(tone.match(text) == nil)
    }

    @Test(arguments: ["Casual mode", "Casual mode.", "formal mode, ", "Very casual mode:", "  casual mode ...  "])
    func aTakeThatIsOnlyThePhraseStripsToNothing(_ text: String) {
        #expect(tone.match(text)?.text == "")
    }

    @Test func aRuleOnThePhraseTurnsItOff() {
        let excluded = tone.excluding(rules: heard("casual mode", "Hey"))
        #expect(excluded.match("Casual mode, hi") == nil)
        #expect(excluded.match("Formal mode, hi")?.preset == .formal)
        #expect(tone.excluding(rules: heard("mode")).match("formal mode, hi") == nil)
        #expect(tone.excluding(rules: heard("formal")).match("casual mode, hi")?.preset == .casual)
    }

    @Test func aRuleThatRunsAcrossTheCutKeepsThePhraseInTheText() {
        let across = tone.excluding(rules: heard("mode, switch"))
        #expect(across.match("Casual mode, switch the lights.") == nil)
        #expect(across.match("Casual mode, turn on the lights.")?.preset == .casual)
        #expect(across.match("Formal mode, switch the lights.") == nil)
        #expect(tone.excluding(rules: heard("switch the")).match("Casual mode, switch the lights.")?.preset == .casual)
    }

    @Test func aRuleJoinedByAnUnderscoreDoesNotBlockThePhrase() {
        let across = tone.excluding(rules: heard("mode, switch"))
        // "switch_lights" is one word to the dictionary, so the rule could never have applied there.
        #expect(across.match("Casual mode, switch_lights on")?.preset == .casual)
        #expect(across.match("Casual mode, switch the lights") == nil)
        // A rule written with an underscore stays one word and still blocks when it overlaps the cut.
        let joined = tone.excluding(rules: heard("mode, switch_lights"))
        #expect(joined.match("Casual mode, switch_lights on") == nil)
        #expect(joined.match("Casual mode, switch lights on")?.preset == .casual)
    }

    @Test func aRuleStartingOnPunctuationTheCutRemovesBlocksThePhrase() {
        // The dictionary matches the heard text literally, so ", casual_mode" runs on the comma the cut would drop.
        let rule = tone.excluding(rules: heard(", casual_mode"))
        #expect(rule.match("Casual mode , casual_mode is enabled") == nil)
        #expect(rule.match("Casual mode, hi , casual_mode")?.preset == .casual)
    }

    @Test func aRuleInADiscardedRemainderBlocksThePhrase() {
        // "1." is only a list marker, so the tone drops the remainder too and the rule would lose its text.
        let rule = tone.excluding(rules: heard("1."))
        #expect(rule.match("Casual mode, 1.") == nil)
        #expect(rule.match("Casual mode, step 1. done")?.preset == .casual)
    }

    @Test func aRuleWithPunctuationAwayFromTheCutDoesNotBlockThePhrase() {
        let rule = tone.excluding(rules: heard("see you, soon"))
        #expect(rule.match("Casual mode, see you, soon")?.preset == .casual)
    }

    @Test func aRulesWrittenFormOrAMissingReplacementDoesNotBlockThePhrase() {
        let written = tone.excluding(rules: [DictionaryRule(heard: "mail", written: "mode, switch")])
        #expect(written.match("Casual mode, switch the lights.")?.preset == .casual)
        let empty = tone.excluding(rules: [DictionaryRule(heard: "mode, switch", written: "")])
        #expect(empty.match("Casual mode, switch the lights.")?.preset == .casual)
    }

    @Test func aRuleInTheKeptTextDoesNotBlockThePhrase() {
        // The rule matches the same words before and after the cut, only at a new offset.
        let rule = tone.excluding(rules: [DictionaryRule(heard: "see you", written: "x")])
        #expect(rule.match("Casual mode, see you at six")?.text == "see you at six")
        #expect(rule.match("  Casual mode,   see you")?.text == "see you")
    }

    @Test func trimsTheLeadingWordTimings() {
        func timing(_ word: String) -> WordTiming { WordTiming(word: word, start: 0, end: 0, confidence: 1) }
        let words = ["Very", "casual", "mode,", "hey", "there"].map(timing)
        #expect(SpokenTone.trimmed(words, phrase: ["very", "casual", "mode"]).map(\.word) == ["hey", "there"])
        let apart = ["Casual", "mode", ",", "mode", "x"].map(timing)
        #expect(SpokenTone.trimmed(apart, phrase: ["casual", "mode"]).map(\.word) == ["mode", "x"])
        let glued = ["Formal", "hello"].map(timing)
        #expect(SpokenTone.trimmed(glued, phrase: ["formal", "mode"]).map(\.word) == ["hello"])
    }
}
