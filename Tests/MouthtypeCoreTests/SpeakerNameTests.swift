import Foundation
import Testing
@testable import MouthtypeCore

@Suite struct SpeakerNameTests {
    @Test func aNameIsTrimmedAndKeptOnOneLine() {
        #expect(SpeakerName.clean("  Ana  ") == "Ana")
        #expect(SpeakerName.clean("Ana\nMaria\r\nLopez") == "Ana Maria Lopez")
        #expect(SpeakerName.clean("Ana \t\t  Maria") == "Ana Maria")
    }

    @Test(arguments: ["\u{2028}", "\u{2029}", "\u{85}", "\u{0B}", "\u{0C}"])
    func lineAndParagraphSeparatorsBecomeASpace(separator: String) {
        #expect(SpeakerName.clean("Ana\(separator)Maria") == "Ana Maria")
    }

    @Test(arguments: [
        "\u{0}", "\u{1B}", "\u{7F}", "\u{9F}", "\u{200B}", "\u{200D}", "\u{200E}", "\u{202E}", "\u{2066}", "\u{FEFF}", "\u{AD}", "\u{34F}", "\u{3164}",
        "\u{2800}", "\u{E000}", "\u{E0041}",
    ])
    func controlAndInvisibleCharactersAreDropped(character: String) {
        #expect(SpeakerName.clean("A\(character)na") == "Ana")
        #expect(SpeakerName.clean(character) == nil)
    }

    @Test(arguments: [
        ("Ana --> Bo", "Ana -- Bo"), ("<v Bob>Ana", "v BobAna"), ("<b>Ana</b>", "bAna/b"), ("{\\an8}Ana", "an8Ana"), ("Ana\\NBo", "AnaNBo"),
    ])
    func nothingThatIsSubtitleMarkupSurvives(typed: String, cleaned: String) {
        #expect(SpeakerName.clean(typed) == cleaned)
    }

    @Test func aNameStopsAtSixtyCharacters() {
        #expect(SpeakerName.clean(String(repeating: "a", count: 61)) == String(repeating: "a", count: 60))
        #expect(SpeakerName.clean(String(repeating: "é", count: 60)) == String(repeating: "é", count: 60))
        // A cut that lands after a space doesn't keep it.
        #expect(SpeakerName.clean(String(repeating: "a", count: 59) + " b") == String(repeating: "a", count: 59))
    }

    @Test func ordinaryNamesAreLeftAsTyped() {
        for name in ["Émilie O\u{2019}Neil", "世界 さん", "Dr. Ana (host)", "Tom & Jerry", "Speaker 2", "Zoë-Ann: notes"] {
            #expect(SpeakerName.clean(name) == name)
        }
    }

    @Test func aNameWithNothingLeftIsNoName() {
        for typed in ["", "   ", "\n", "<>", "\u{200B}\u{200B}"] { #expect(SpeakerName.clean(typed) == nil) }
    }

    @Test func renamingATurnCleansTheNameAndAnEmptyOneGoesBackToTheNumber() {
        var turn = SpeakerTurn(speaker: 3, words: [])
        #expect(turn.name == nil && turn.label == "Speaker 3")
        turn.rename("  Ana\n")
        #expect(turn.name == "Ana" && turn.label == "Ana" && turn.speaker == 3)
        turn.rename(" ")
        #expect(turn.name == nil && turn.label == "Speaker 3")
    }

    @Test func aHostileNameCannotBreakASubtitleFile() {
        var turn = SpeakerTurn(speaker: 1, words: [WordTiming(word: "Hi.", start: 0, end: 1, confidence: 1)])
        turn.rename("A>\n\n2\n00:00:09,000 --> 00:00:10,000\n<i>B & C")
        let name = turn.label
        #expect(!name.contains("\n") && !name.contains("-->") && !name.contains("<") && !name.contains(">"))
        let srt = SubtitleFormatter.srt(turns: [turn]), vtt = SubtitleFormatter.vtt(turns: [turn])
        #expect(srt == "1\n00:00:00,000 --> 00:00:01,000\n\(name): Hi.\n")
        #expect(vtt == "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\n<v \(name.replacingOccurrences(of: "&", with: "&amp;"))>Hi.\n")
        #expect(name.contains("&") && vtt.contains("&amp;"))
    }
}
