import Foundation
import Testing
@testable import MouthtypeCore

@Suite struct SubtitleFormatterTests {
    private func word(_ text: String, _ start: Double, _ end: Double) -> WordTiming {
        WordTiming(word: text, start: start, end: end, confidence: 1)
    }

    @Test func sentencePunctuationEndsACue() {
        let cues = SubtitleFormatter.cues(from: [
            word("Hello", 0, 0.4), word("there.", 0.4, 0.9), word("How", 1.0, 1.2), word("are", 1.2, 1.4), word("you?", 1.4, 1.8),
        ])
        #expect(
            cues == [
                SubtitleCue(start: 0, end: 0.9, text: "Hello there."),
                SubtitleCue(start: 1.0, end: 1.8, text: "How are you?"),
            ])
    }

    @Test func aPauseOverSixTenthsOfASecondSplitsACue() {
        let cues = SubtitleFormatter.cues(from: [word("one", 0, 0.3), word("two", 0.8, 1.0), word("three", 1.7, 2.0)])
        #expect(cues.map(\.text) == ["one two", "three"])
    }

    @Test func aCueStopsBeforeEightyFourCharactersOrSevenSeconds() {
        let long = (0..<20).map { word("word\($0)", Double($0) * 0.1, Double($0) * 0.1 + 0.1) }
        let byLength = SubtitleFormatter.cues(from: long)
        #expect(byLength.count > 1 && byLength.allSatisfy { $0.text.count <= 84 })
        let slow = (0..<10).map { word("w", Double($0), Double($0) + 0.9) }
        let byTime = SubtitleFormatter.cues(from: slow)
        #expect(byTime.count > 1 && byTime.allSatisfy { $0.end - $0.start <= 7 })
    }

    @Test func srtNumbersCuesAndUsesCommaMilliseconds() {
        let output = SubtitleFormatter.srt(words: [word("Hi.", 0.5, 1.25), word("Bye.", 2, 2.5)])
        #expect(output == "1\n00:00:00,500 --> 00:00:01,250\nHi.\n\n2\n00:00:02,000 --> 00:00:02,500\nBye.\n")
    }

    @Test func vttStartsWithTheHeaderUsesDotsAndEscapesMarkup() {
        let output = SubtitleFormatter.vtt(words: [word("a<b", 0, 1), word("&c.", 1, 2)])
        #expect(output == "WEBVTT\n\n00:00:00.000 --> 00:00:02.000\na&lt;b &amp;c.\n")
    }

    @Test func timestampsRunPastOneHour() {
        #expect(SubtitleFormatter.timestamp(3_661.5, separator: ",") == "01:01:01,500")
        #expect(SubtitleFormatter.timestamp(36_000.001, separator: ".") == "10:00:00.001")
        let output = SubtitleFormatter.srt(words: [word("late.", 3_725.25, 3_726)])
        #expect(output == "1\n01:02:05,250 --> 01:02:06,000\nlate.\n")
    }

    @Test func emptyInputGivesAnEmptySrtAndABareVttHeader() {
        #expect(SubtitleFormatter.srt(words: []) == "")
        #expect(SubtitleFormatter.vtt(words: []) == "WEBVTT\n\n")
        #expect(SubtitleFormatter.cues(from: [word("  ", 0, 1), word("bad", .nan, 1)]).isEmpty)
    }

    @Test func anIsolatedZeroDurationWordStillGetsAPositiveCue() {
        let words = [word("Done.", 0, 1), word("Um", 2, 2)]
        #expect(SubtitleFormatter.srt(words: words).hasSuffix("2\n00:00:02,000 --> 00:00:02,001\nUm\n"))
        #expect(SubtitleFormatter.vtt(words: words).hasSuffix("00:00:02.000 --> 00:00:02.001\nUm\n"))
    }

    @Test func pausesCompareInWholeMilliseconds() {
        #expect(SubtitleFormatter.cues(from: [word("a", 0, 0.2), word("b", 0.8, 1)]).count == 1)
        #expect(SubtitleFormatter.cues(from: [word("a", 0, 0.2), word("b", 0.801, 1)]).count == 2)
    }

    @Test func sentenceEndsIncludeUnicodeTerminatorsAndClosingQuotes() {
        let japanese = SubtitleFormatter.cues(from: [word("終わり。", 0, 0.5), word("次", 0.5, 1)])
        #expect(japanese.map(\.text) == ["終わり。", "次"])
        let quoted = SubtitleFormatter.cues(from: [word("\"Go.\u{201D}", 0, 0.5), word("Then", 0.5, 1)])
        #expect(quoted.map(\.text) == ["\"Go.\u{201D}", "Then"])
    }

    @Test func japaneseUnitsJoinWithoutSpacesAndLatinStillGetThem() {
        let output = SubtitleFormatter.srt(words: [word("ありが", 0, 0.3), word("とう", 0.3, 0.6), word("ok", 0.6, 0.8)])
        #expect(output == "1\n00:00:00,000 --> 00:00:00,800\nありがとう ok\n")
    }

    @Test func timestampsKeepCountingPastOneHour() {
        let words = [word("Late.", 3_661.5, 3_662.25), word("Later.", 7_199, 7_199.999)]
        #expect(
            SubtitleFormatter.srt(words: words)
                == "1\n01:01:01,500 --> 01:01:02,250\nLate.\n\n2\n01:59:59,000 --> 01:59:59,999\nLater.\n")
        #expect(SubtitleFormatter.vtt(words: words).contains("01:01:01.500 --> 01:01:02.250\nLate."))
    }

    @Test func aSingleOversizedUnitIsSplitIntoBoundedCues() {
        let long = String(repeating: "a", count: 200)
        let byLength = SubtitleFormatter.cues(from: [word(long, 0, 3)])
        #expect(byLength.count == 3 && byLength.allSatisfy { $0.text.count <= 84 })
        #expect(byLength.map(\.text).joined() == long)
        let slow = SubtitleFormatter.cues(from: [word("stretched", 0, 20)])
        #expect(slow.count == 3 && slow.allSatisfy { $0.end - $0.start <= 7 })
        #expect(slow.map(\.text).joined() == "stretched")
        #expect(slow.first?.start == 0 && slow.last?.end == 20)
    }
}
