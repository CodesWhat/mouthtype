import Foundation
import Testing
@testable import MouthtypeCore

@Suite struct SpokenSendTests {
    private let send = SpokenSend(phrases: ["send it", "send message"])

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

    @Test(arguments: ["- hello", "1. hello", "3", "1.5", "$", "👍", "- 👍"])
    func anythingElseIsContent(_ text: String) {
        #expect(SpokenSend.hasContent(text))
    }

    @Test func aPhraseOverlappingAHeardTextIsLeftOut() {
        let kept = send.excluding(heard: ["Send It", "Sending it", "messages"])
        #expect(kept.strip("Okay send it") == nil)
        #expect(kept.strip("Okay send message") == "Okay")
        #expect(send.excluding(heard: ["please send message today"]).strip("ok send message") == nil)
        #expect(send.excluding(heard: ["send"]).strip("ok send it") == nil)
        #expect(send.excluding(heard: ["resend it"]).strip("ok send it") == "ok")
        #expect(send.excluding(heard: []).strip("ok send it") == "ok")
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
}
