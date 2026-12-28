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
        "\u{0}", "\u{1B}", "\u{7F}", "\u{9F}", "\u{200B}", "\u{200E}", "\u{202E}", "\u{2066}", "\u{FEFF}", "\u{AD}", "\u{34F}", "\u{3164}",
        "\u{2800}", "\u{E000}", "\u{E0041}",
    ])
    func controlAndInvisibleCharactersAreDropped(character: String) {
        #expect(SpeakerName.clean("A\(character)na") == "Ana")
        #expect(SpeakerName.clean(character) == nil)
    }

    @Test(arguments: [
        // Persian, with a non-joiner between two letters.
        "\u{0645}\u{06CC}\u{200C}\u{062E}\u{0648}\u{0627}\u{0647}",
        // Devanagari and Sinhala, with a joiner after the virama.
        "\u{0915}\u{094D}\u{200D}\u{0937}", "\u{0DC1}\u{0DCA}\u{200D}\u{0DBB}\u{0DD3}",
        // Joined emoji, one of them through a variation selector.
        "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", "\u{1F3F3}\u{FE0F}\u{200D}\u{1F308}",
        "\u{1F469}\u{1F3FD}\u{200D}\u{2695}\u{FE0F}",
    ])
    func joinersBetweenLettersStay(name: String) {
        #expect(scalars(SpeakerName.clean(name)) == scalars(name))
        #expect(scalars(SpeakerName.clean("  \(name)\n")) == scalars(name))
    }

    @Test(arguments: ["\u{200C}", "\u{200D}"])
    func joinersAtTheEndsOrOnTheirOwnAreDropped(joiner: String) {
        func cleaned(_ typed: String) -> [UInt32] { scalars(SpeakerName.clean(typed)) }
        #expect(SpeakerName.clean(joiner) == nil && SpeakerName.clean("\(joiner)\(joiner) \(joiner)") == nil)
        #expect(cleaned("\(joiner)Ana\(joiner)") == scalars("Ana"))
        #expect(cleaned("A \(joiner) B") == scalars("A B"))
        #expect(cleaned("A\(joiner) B\(joiner)") == scalars("A B"))
        #expect(cleaned("A \(joiner)B") == scalars("A B"))
        #expect(cleaned("A\(joiner)\(joiner)B") == scalars("A\(joiner)B"))
        #expect(cleaned("A\(joiner)\u{200B}") == scalars("A"))
        #expect(cleaned("A\u{200B}\(joiner)B") == scalars("A\(joiner)B"))
        #expect(cleaned("1\(joiner)2") == scalars("12"))
        #expect(cleaned("a\(joiner)-b") == scalars("a-b"))
        // A cut that would leave one at the end drops it.
        #expect(cleaned(String(repeating: "a", count: 60) + "\(joiner)b") == scalars(String(repeating: "a", count: 60)))
    }

    /// Na, nna, ra, la, lla and ka, which with a virama and a joiner spell a legacy chillu.
    @Test(arguments: ["\u{0D28}", "\u{0D23}", "\u{0D30}", "\u{0D32}", "\u{0D33}", "\u{0D15}"])
    func aMalayalamChilluKeepsItsJoinerAtTheEndOfAWord(consonant: String) {
        let chillu = "\(consonant)\u{0D4D}\u{200D}"
        for typed in [chillu, "\u{0D05}\(chillu)", "\(chillu) Kumar", "\(chillu), jr", "(\(chillu))", String(repeating: "a", count: 59) + chillu] {
            #expect(scalars(SpeakerName.clean(typed)) == scalars(typed), "\(scalars(typed))")
        }
        #expect(scalars(SpeakerName.clean("\(chillu)\u{200D}")) == scalars(chillu))
    }

    @Test(arguments: [
        // Another Malayalam consonant, a chillu consonant without its virama, a non-joiner, and another script's virama.
        "\u{0D2E}\u{0D4D}\u{200D}", "\u{0D28}\u{200D}", "\u{0D28}\u{0D4D}\u{200C}", "\u{0915}\u{094D}\u{200D}",
        "\u{0D4D}\u{200D}",
    ])
    func anyOtherJoinerAtTheEndOfAWordIsDropped(typed: String) {
        let kept = Array(scalars(typed).dropLast())
        #expect(scalars(SpeakerName.clean(typed)) == kept)
        #expect(scalars(SpeakerName.clean("\(typed) Ana")) == kept + scalars(" Ana"))
    }

    private func scalars(_ text: String?) -> [UInt32] { (text ?? "").unicodeScalars.map(\.value) }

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
