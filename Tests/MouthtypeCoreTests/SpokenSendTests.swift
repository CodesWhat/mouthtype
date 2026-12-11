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

    @Test func phrasesAreMatchedCaseInsensitivelyAndTheLongestWins() {
        let spoken = SpokenSend(phrases: ["It", "Please Send It"])
        #expect(spoken.strip("Done. Please send it.") == "Done.")
        #expect(spoken.strip("Done, it") == "Done")
    }
}
