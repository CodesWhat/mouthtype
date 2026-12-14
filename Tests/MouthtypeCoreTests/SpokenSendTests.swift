import Foundation
import Testing
@testable import MouthtypeCore

@Suite struct SpokenSendTests {
    private let send = SpokenSend(phrases: ["send it", "send message"])

    /// One rule per heard text, each written as something that shares no words with any phrase.
    private func heard(_ texts: String...) -> [DictionaryRule] {
        texts.map { DictionaryRule(heard: $0, written: "§") }
    }

    @Test(arguments: [
        TextCase("Sounds good send it", "Sounds good"),
        TextCase("Sounds good. Send it.", "Sounds good."),
        TextCase("Sounds good, send it.", "Sounds good."),
        TextCase("Sounds good, send it", "Sounds good"),
        TextCase("Are we set? Send it!", "Are we set?"),
        TextCase("See you at noon, send message.", "See you at noon."),
        TextCase("SEND IT", ""),
        TextCase("Send it.", ""),
        TextCase("  send message?! ", ""),
        TextCase("Sounds good - send it...", "Sounds good."),
        TextCase("Thanks, SeNd It.", "Thanks."),
        TextCase("Ready! \u{2014} send it.", "Ready!"),
        TextCase("Ready? - send it.", "Ready?"),
        TextCase("Ready \u{2014} send it.", "Ready."),
    ])
    func stripsAPhraseAtTheEnd(_ c: TextCase) {
        #expect(send.strip(c.input) == c.expected)
    }

    @Test(arguments: [
        "Please send it to Dana.",
        "Send it over and then call me.",
        "I will resend it",
        "Do not send items",
        "Send itinerary",
        "send",
        "it",
        "Send  message later",
        "",
        "...",
    ])
    func ignoresAPhraseThatIsNotTheEnd(_ text: String) {
        #expect(send.strip(text) == nil)
    }

    @Test func anEmptyPhraseListNeverMatches() {
        #expect(SpokenSend(phrases: []).strip("send it") == nil)
        #expect(SpokenSend(phrases: ["", "  ", "..."]).strip("send it") == nil)
    }

    @Test(arguments: ["send it 👍", "Send it ✅.", "send it $", "send it +", "send it 👍 !"])
    func aSymbolOrEmojiAfterThePhraseMeansNoMatch(_ text: String) {
        #expect(send.strip(text) == nil)
    }

    @Test func aPhraseWithOtherCharactersIsDroppedNotShortened() {
        let spoken = SpokenSend(phrases: ["C++", "go go!", "don't", "send-it", "ship it"])
        #expect(spoken.strip("I like C++") == nil)
        #expect(spoken.strip("let's go go!") == nil)
        #expect(spoken.strip("go go") == nil)
        #expect(spoken.strip("no, don't") == nil)
        #expect(spoken.strip("Done, ship it") == "Done")
        #expect(SpokenSend(phrases: ["C++", "a/b"]).strip("send it") == nil)
        #expect(SpokenSend(phrases: ["C++"]).strip("C") == nil)
    }

    @Test func emojiAndSymbolsBeforeThePhraseCountAsContent() {
        #expect(send.strip("👍 send it") == "👍")
        #expect(send.strip("$5 send it") == "$5")
        #expect(send.strip("- send it") == "")
        #expect(send.strip("... send it.") == "")
        #expect(send.strip(" , send it") == "")
    }

    @Test func wordsMatchWithAProperCaseInsensitiveComparison() {
        let greek = SpokenSend(phrases: ["στείλε το", "ΟΔΟΣ"])
        #expect(greek.strip("Εντάξει ΣΤΕΊΛΕ ΤΟ") == "Εντάξει")
        #expect(greek.strip("Εντάξει στείλε το") == "Εντάξει")
        // Final sigma and capital sigma are the same letter.
        #expect(greek.strip("Εντάξει οδος") == "Εντάξει")
        #expect(greek.strip("Εντάξει οδός") == nil)
        #expect(SpokenSend(phrases: ["strasse"]).strip("Hello STRASSE") == "Hello")
    }

    @Test func aKeycapOrFlagIsContentNotPunctuation() {
        #expect(send.strip("send it #️⃣") == nil)
        #expect(send.strip("Okay send it 🇺🇸") == nil)
        #expect(send.strip("#️⃣ send it") == "#️⃣")
        #expect(send.strip("Okay #️⃣ send it") == "Okay #️⃣")
        #expect(SpokenSend.hasContent("#️⃣"))
    }

    @Test(arguments: ["", " ", "- ", "-", "• ", "1. ", "2) ", "- \n- ", "...", " , ;"])
    func textOfOnlyMarkersAndPunctuationHasNoContent(_ text: String) {
        #expect(!SpokenSend.hasContent(text))
    }

    @Test(arguments: ["- hello", "1. hello", "3", "1.5", "$", "👍", "- 👍", "1. 2. hello", "1. 2", "1. - hello", "1. 2. -", "1. 2.", "- 1.", "1. 42.\n2. 17.\nSend it."])
    func anythingElseIsContent(_ text: String) {
        #expect(SpokenSend.hasContent(text))
    }

    @Test func aPhraseOverlappingAHeardTextIsLeftOut() {
        let kept = send.excluding(rules: heard("Send It", "Sending it", "messages"))
        #expect(kept.strip("Okay send it") == nil)
        #expect(kept.strip("Okay send message") == "Okay")
        #expect(send.excluding(rules: heard("please send message today")).strip("ok send message") == nil)
        #expect(send.excluding(rules: heard("send")).strip("ok send it") == nil)
        #expect(send.excluding(rules: heard("resend it")).strip("ok send it") == "ok")
        #expect(send.excluding(rules: []).strip("ok send it") == "ok")
    }

    @Test func aRuleOverlappingThePhraseOnlyPartlyStopsTheSend() {
        let kept = send.excluding(rules: heard("please send"))
        #expect(kept.strip("Okay, please send it") == nil)
        #expect(kept.strip("Okay, PLEASE send message.") == nil)
        // The rule's words are elsewhere in the take, or only part of a word, or on the far side of the phrase.
        #expect(kept.strip("Please send the draft, then send it") == "Please send the draft, then")
        #expect(kept.strip("Okay, please sending send it") == "Okay, please sending")
        #expect(kept.strip("Okay, please resend it") == nil)
        #expect(kept.strip("Okay send it") == "Okay")
        #expect(send.excluding(rules: heard("it today")).strip("Okay send it") == "Okay")
    }

    @Test func aRuleJoinedByAnUnderscoreDoesNotStopTheSend() {
        let kept = send.excluding(rules: heard("ok send"))
        // "my_ok" is one word to the dictionary, so the rule could never have applied there.
        #expect(kept.strip("Say my_ok send it") == "Say my_ok")
        #expect(kept.strip("Say ok send it") == nil)
        // A rule written with an underscore stays one word and still blocks when it overlaps the phrase.
        let joined = send.excluding(rules: heard("my_ok send"))
        #expect(joined.strip("Say my_ok send it") == nil)
        #expect(joined.strip("Say my ok send it") == "Say my ok")
    }

    @Test func aRuleEndingOnPunctuationTheCutStripsStopsTheSend() {
        // The dictionary matches the heard text literally, so "send_it ," runs on the comma the send would strip.
        let rule = send.excluding(rules: heard("send_it ,"))
        #expect(rule.strip("Check send_it , send it") == nil)
        #expect(rule.strip("Check send_it. Send it") == "Check send_it.")
    }

    @Test func aRuleOverlappingItselfStillStopsTheSend() {
        // The dictionary replaces "Check send" then the last two "send"s, which cross the cut.
        let rule = send.excluding(rules: heard("Check send", "send send"))
        #expect(rule.strip("Check send send send it") == nil)
    }

    @Test func aRuleWithPunctuationAwayFromTheCutDoesNotStopTheSend() {
        let rule = send.excluding(rules: heard("check, now"))
        #expect(rule.strip("Check, now send it") == "Check, now")
    }

    @Test func aRuleWrittenAsThePhraseTakesItOut() {
        // Boosting can supply "Send It" from a rule heard as something else.
        let kept = send.excluding(rules: [DictionaryRule(heard: "Sendit", written: "Send It")])
        #expect(kept.strip("Okay send it") == nil)
        #expect(kept.strip("Okay send message") == "Okay")
        let partial = send.excluding(rules: [DictionaryRule(heard: "Sendit", written: "Please Send")])
        // A written form that only partly overlaps the phrase can't change a take the dictionary never rewrites there.
        #expect(partial.strip("Okay, please send it") == "Okay, please")
    }

    @Test func aRuleMatchingOnlyThePutBackEndingDoesNotStopTheSend() {
        // The "!" stays in the text, moved onto "(Okay)", and the rule matches it there as it did before the cut.
        let rule = send.excluding(rules: [DictionaryRule(heard: "!", written: ".")])
        #expect(rule.strip("(Okay) , send it !") == "(Okay)!")
        // Without the put-back "!" the kept text loses the match the dictionary made.
        #expect(rule.strip("Okay send it !") == nil)
    }

    @Test func aLosingOverlappingCandidateAcrossTheCutStillStopsTheSend() {
        // Later stages can change which candidate wins, so "draft, send" blocks even while "Check draft" beats it here.
        let rules = [DictionaryRule(heard: "Check draft", written: "Review"), DictionaryRule(heard: "draft, send", written: "Ship")]
        #expect(send.excluding(rules: rules).strip("Check draft, send it") == nil)
        // With the winner gone from the text, "draft, send" is the match and it runs across the cut.
        #expect(send.excluding(rules: rules).strip("Read the draft, send it") == nil)
    }

    @Test func fillerRemovalCannotFlipTheWinnerUnderTheGuard() {
        // Once "um" goes, "draft, send" would beat "Check um draft" and run across the cut.
        let rules = [DictionaryRule(heard: "Check um draft", written: "Review"), DictionaryRule(heard: "draft, send", written: "Ship")]
        #expect(send.excluding(rules: rules).strip("Check um draft, send it") == nil)
    }

    @Test func aHeldBackJoinedSpellingCannotHideARuleAcrossTheCut() {
        // Cleanup holds "book mark" out of the first dictionary pass, so "mark, send" would apply to the uncut take.
        let rules = [DictionaryRule(heard: "book mark", written: "bookmark"), DictionaryRule(heard: "mark, send", written: "Ship")]
        #expect(send.excluding(rules: rules).strip("Check book mark, send it") == nil)
    }

    @Test func aSecondOverlappingHitOfTheSameRuleAcrossTheCutStopsTheSend() {
        let rules = [
            DictionaryRule(heard: "Check um send then send", written: "Review"),
            DictionaryRule(heard: "Check send", written: "Inspect"),
            DictionaryRule(heard: "send then send", written: "Ship"),
        ]
        #expect(send.excluding(rules: rules).strip("Check um send then send then send it") == nil)
    }

    @Test func aCandidateOnlyTheCutCreatesStopsTheSendEvenWhenADeferredRuleMasksIt() {
        let rules = [DictionaryRule(heard: "book mark", written: "bookmark"), DictionaryRule(heard: "mark.", written: "flagged.")]
        #expect(send.excluding(rules: rules).strip("Check book mark, send it.") == nil)
    }

    @Test func aKeptTextThatMergesGraphemesStopsTheSend() {
        // The put-back period merges into the U+0600 before it, so the returned string isn't the text that was checked.
        let rules = [DictionaryRule(heard: ".", written: "!")]
        #expect(send.excluding(rules: rules).strip("Check \u{0600}\n, send it .") == nil)
    }

    @Test func aRulesWrittenFormOrAMissingReplacementDoesNotStopTheSend() {
        // The dictionary only reads a rule's heard text, and ignores a rule with nothing written.
        let written = [DictionaryRule(heard: "mail", written: "draft, send")]
        #expect(send.excluding(rules: written).strip("Check draft, send it") == "Check draft")
        let empty = [DictionaryRule(heard: "draft, send", written: "")]
        #expect(send.excluding(rules: empty).strip("Check draft, send it") == "Check draft")
        // The same text as a real heard rule does stop it.
        let real = [DictionaryRule(heard: "draft, send", written: "Ship")]
        #expect(send.excluding(rules: real).strip("Check draft, send it") == nil)
    }

    @Test func aWrittenFormCannotHideARealRuleAcrossTheCut() {
        // "Check send" takes the first two words, so the dictionary's "send send" is the last two, which cross the cut. A
        // rule whose written form is "Check send send" would have taken the first three and hidden that.
        let rules = [
            DictionaryRule(heard: "Check send", written: "ok"),
            DictionaryRule(heard: "send send", written: "x"),
            DictionaryRule(heard: "mail", written: "Check send send"),
        ]
        #expect(send.excluding(rules: rules).strip("Check send send send it") == nil)
    }

    @Test func aCutThatCreatesANewDictionaryMatchStopsTheSend() {
        // "send_it." is no match in "Check send_it, send it." but is in the "Check send_it." the cut would leave.
        let rule = send.excluding(rules: [DictionaryRule(heard: "send_it.", written: "done")])
        #expect(rule.strip("Check send_it, send it.") == nil)
        // The comma the cut drops is not what the rule needs: a take that already ends "send_it." keeps its match.
        #expect(rule.strip("Check send_it. Send it.") == "Check send_it.")
    }

    @Test func matchReportsWhereThePhraseBegins() {
        #expect(send.match("Okay, send it.")?.cut == 6)
    }

    @Test func trimmingTimingsDropsOnlyWhatLiesInsideTheCut() {
        let words = [
            WordTiming(word: "Okay", start: 0.0, end: 0.3, confidence: 1),
            WordTiming(word: "send", start: 0.4, end: 0.7, confidence: 1),
            WordTiming(word: "it.", start: 0.7, end: 1.0, confidence: 1),
        ]
        let text = "Okay send it."
        let cut = send.match(text)?.cut ?? -1
        #expect(SpokenSend.trimmed(words, in: text, cut: cut) == [words[0]])
    }

    @Test func timingsAlignFromTheEndDespitePunctuationSpacing() {
        let words = [
            WordTiming(word: "Book", start: 0.0, end: 0.2, confidence: 1),
            WordTiming(word: "it", start: 0.2, end: 0.4, confidence: 1),
            WordTiming(word: ".", start: 0.4, end: 0.45, confidence: 1),
            WordTiming(word: "Then", start: 0.5, end: 0.7, confidence: 1),
            WordTiming(word: "send", start: 0.7, end: 0.9, confidence: 1),
            WordTiming(word: "it.", start: 0.9, end: 1.0, confidence: 1),
        ]
        let text = "Book it . Then send it."
        let cut = send.match(text)?.cut ?? -1
        #expect(SpokenSend.trimmed(words, in: text, cut: cut) == Array(words[0...3]))
    }

    @Test func aGluedWordThatStartsBeforeTheCutKeepsItsTiming() {
        let words = [
            WordTiming(word: "Okay", start: 0.0, end: 0.3, confidence: 1),
            WordTiming(word: "good\u{2014}send", start: 0.4, end: 0.8, confidence: 0.7),
            WordTiming(word: "it.", start: 0.8, end: 1.0, confidence: 1),
        ]
        let text = "Okay good\u{2014}send it."
        #expect(send.strip(text) == "Okay good.")
        let cut = send.match(text)?.cut ?? -1
        #expect(SpokenSend.trimmed(words, in: text, cut: cut) == [words[0], words[1]])
    }

    @Test func aTimingThatCantBeFoundInTheTextStays() {
        let words = [
            WordTiming(word: "ok", start: 0.0, end: 0.3, confidence: 1),
            WordTiming(word: "zzz", start: 0.4, end: 0.5, confidence: 1),
            WordTiming(word: "send", start: 0.5, end: 0.8, confidence: 1),
            WordTiming(word: "it", start: 0.8, end: 1.0, confidence: 1),
        ]
        #expect(SpokenSend.trimmed(words, in: "ok send it", cut: 3) == [words[0], words[1]])
    }

    @Test func matchReportsHowManyWordsThePhraseTook() {
        #expect(send.match("ok send message.")?.phraseWords == 2)
    }

    @Test func anyUnicodeWhitespaceSeparatesThePhraseWords() {
        #expect(send.strip("Okay send\u{00A0}it") == "Okay")
        #expect(send.strip("Okay send\u{2003}\u{3000}it.") == "Okay.")
        #expect(send.strip("Okay send\tit") == "Okay")
        #expect(send.strip("Okay send\nit") == "Okay")
        #expect(send.strip("Okay send, it") == nil)
    }

    @Test func phrasesAreMatchedCaseInsensitivelyAndTheLongestWins() {
        let spoken = SpokenSend(phrases: ["It", "Please Send It"])
        #expect(spoken.strip("Done. Please send it.") == "Done.")
        #expect(spoken.strip("Done, it") == "Done")
    }

    @Test func aSpaceCarryingAMarkIsALiteralCharacterToTheCutCheck() {
        // Collapsing "a\n\u{0301}\n\u{0301}" joins an inserted space to each mark, giving "a", " \u{0301}", " \u{0301}",
        // which the matcher reads as literal characters. The cut check must weigh them that way, not as whitespace.
        let spoken = SpokenSend(phrases: ["s"])
        let rules = [
            DictionaryRule(heard: "!a", written: "§"),
            DictionaryRule(heard: "a\n\u{0301}\n\u{0301}", written: "§"),
        ]
        #expect(spoken.excluding(rules: rules).strip("!a \u{0301} \u{0301} s") == nil)
    }
}
