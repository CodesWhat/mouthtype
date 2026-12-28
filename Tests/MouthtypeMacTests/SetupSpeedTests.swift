import MouthtypeCore
import Testing

@testable import MouthtypeMac

@Suite struct SetupSpeedTests {
    private func speed(_ words: Int, in speechMs: Int, typing: Double = StatsEngine.defaultTypingWPM) -> SetupSpeed {
        SetupSpeed(transcript: Array(repeating: "word", count: words).joined(separator: " "), speechMs: speechMs, typingWPM: typing)
    }

    @Test(arguments: [(3, 5_000), (4, 10_000), (5, 2_999), (8, 0)])
    func aShortTakeIsNotMeasured(words: Int, speechMs: Int) {
        let result = speed(words, in: speechMs)
        #expect(result.verdict == .tooShort)
        #expect(result.title == "That works" && result.detail == "Too short to measure your speed.")
    }

    /// Slower, exactly as fast, and faster by less than a tenth.
    @Test(arguments: [(5, 15_000), (10, 15_000), (21, 30_000)])
    func nothingIsClaimedUnlessTheTakeWasFaster(words: Int, speechMs: Int) {
        let result = speed(words, in: speechMs)
        #expect(result.verdict == .noComparison)
        #expect(result.title == "That works" && result.detail == "Your words came through.")
        #expect(result.spoken == "That works. Your words came through.")
    }

    @Test func aSlightlyFasterTakeSaysByHowMuch() {
        let result = speed(11, in: 15_000)
        #expect(result.verdict == .faster(tenths: 11))
        #expect(result.title == "1.1 times as fast as typing")
    }

    @Test func fourTimesReadsWithoutADecimal() {
        let result = speed(8, in: 3_000)
        #expect(result.verdict == .faster(tenths: 40))
        #expect(result.title == "4 times as fast as typing" && result.spokenWPM == 160)
    }

    @Test func everyFigureRoundsTowardTheSmallerClaim() {
        let result = speed(23, in: 8_700)
        #expect(result.title == "3.9 times as fast as typing")
        #expect(result.detail == "23 words in 8.7 seconds, from your test take.")
        #expect(result.spokenRate == "158 words a minute")
        #expect(speed(8, in: 3_001).title == "3.9 times as fast as typing")
        #expect(speed(8, in: 3_001).detail == "8 words in 3.1 seconds, from your test take.")
    }

    @Test func aTimingStatsWouldNotTrustClaimsNothing() {
        #expect(speed(100, in: 3_000).verdict == .noComparison)
    }

    @Test func textWithoutSpacesCountsWordsAsStatsDoes() {
        let text = "今日は会議の資料を友達に送ります"
        let result = SetupSpeed(transcript: text, speechMs: 4_000, typingWPM: 40)
        #expect(result.words == TextMetrics.spokenWordCount(text))
        #expect(result.words >= StatsEngine.minWPMWords && TextMetrics.wordCount(text) == 1)
        #expect(result.verdict != .tooShort)
    }
}
