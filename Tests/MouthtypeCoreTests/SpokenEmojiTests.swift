import Foundation
import Testing
@testable import MouthtypeCore

@Suite struct SpokenEmojiTests {
    private func full(_ text: String, emoji: Bool = true, language: DictationLanguage? = nil) -> String {
        TextPipeline().run(TextPipelineInput(text: text, options: TextPipelineOptions(emoji: emoji), language: language)).text
    }

    @Test(arguments: [
        ("great job thumbs up emoji", "Great job 👍"),
        ("Thumbs Up Emoji", "👍"),
        ("love it red heart emoji and fire emoji", "Love it ❤️ and 🔥"),
        ("ship it rocket emoji.", "Ship it 🚀."),
    ])
    func namedEmojiBecomeTheCharacter(input: String, expected: String) {
        #expect(full(input) == expected)
    }

    @Test func stageAloneLogsAnEdit() {
        let r = SpokenEmoji().apply("nice thumbs up emoji")
        #expect(r.text == "nice 👍")
        #expect(r.edits.count == 1)
        #expect(r.edits.first?.stage == "emoji")
        #expect(r.edits.first?.fromText == "thumbs up emoji")
    }

    @Test func offByDefault() {
        #expect(!TextPipelineOptions.all.emoji)
        #expect(full("thumbs up emoji", emoji: false) == "Thumbs up emoji")
    }

    @Test func nameWithoutTheWordEmojiIsLeftAlone() {
        #expect(SpokenEmoji().apply("give it a thumbs up and a heart").text == "give it a thumbs up and a heart")
        #expect(SpokenEmoji().apply("I need a heart for the fire").text == "I need a heart for the fire")
    }

    @Test func unknownNamesAreLeftAlone() {
        #expect(SpokenEmoji().apply("send the banana emoji").text == "send the banana emoji")
    }

    @Test func mentionedEmojiStayWords() {
        #expect(SpokenEmoji().apply("this fire emoji looks odd").text == "this fire emoji looks odd")
        #expect(SpokenEmoji().apply("which thumbs up emoji").text == "which thumbs up emoji")
    }

    @Test func longestNameWins() {
        #expect(SpokenEmoji().apply("a crying laughing emoji").text == "a 😂")
        #expect(SpokenEmoji().apply("a red heart emoji").text == "a ❤️")
    }

    @Test func englishOnly() {
        #expect(full("thumbs up emoji", language: .german) == "Thumbs up emoji")
        let on = TextPipelineOptions(emoji: true)
        #expect(on.restricted(to: .english).emoji)
        #expect(!on.restricted(to: .german).emoji)
    }

    @Test func smartGuardKeepsTheCharacter() {
        let input = "Great job 👍"
        #expect(SmartCleanupGuard.rejection(input: input, output: "Great job 👍") == nil)
        #expect(SmartCleanupGuard.rejection(input: input, output: "Great job.") != nil)
        #expect(SmartCleanupGuard.rejection(input: input, output: "Great job 🙂") != nil)
    }

    @Test func modelCannotAddDropDuplicateOrReorderEmoji() {
        #expect(SmartCleanupGuard.rejection(input: "Great work today", output: "Great work today 👍") != nil)
        #expect(SmartCleanupGuard.rejection(input: "Great job 👍 👍", output: "Great job 👍") != nil)
        #expect(SmartCleanupGuard.rejection(input: "Nice 👍 🔥", output: "Nice 🔥 👍") != nil)
        #expect(SmartCleanupGuard.rejection(input: "Great job 👍 👍", output: "Great job 👍 👍") == nil)
    }

    @Test func qualifiedUnsupportedNamesAreLeftAlone() {
        #expect(SpokenEmoji().apply("send a blue heart emoji").text == "send a blue heart emoji")
        #expect(SpokenEmoji().apply("send a banana emoji").text == "send a banana emoji")
    }

    @Test func mentionDetectionSkipsModifiers() {
        #expect(SpokenEmoji().apply("this little fire emoji looks odd").text == "this little fire emoji looks odd")
        #expect(SpokenEmoji().apply("which big thumbs up emoji").text == "which big thumbs up emoji")
        #expect(SpokenEmoji().apply("nice little fire emoji").text == "nice little 🔥")
    }

    @Test func hyphenatedNamesMatch() {
        #expect(SpokenEmoji().apply("nice thumbs-up emoji").text == "nice 👍")
        #expect(SpokenEmoji().apply("nice thumbs up-emoji").text == "nice thumbs up-emoji")
    }

    @Test func cleanupPromptTellsTheModelToKeepEmoji() {
        #expect(CleanupPrompt.systemPrompt.contains("emoji"))
    }
}
