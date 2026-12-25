import Foundation
import Testing
import WhisperKit
import struct WhisperKit.WordTiming
@testable import MouthtypeCore

@Suite struct SilentSpansTests {
    private func tone(_ seconds: Double, level: Float) -> [Float] {
        (0..<Int(seconds * 16_000)).map { level * sin(Float($0) * 2 * .pi * 220 / 16_000) }
    }

    /// Speech-like rise and fall: 150 ms bursts with 100 ms dips to a fiftieth of the level.
    private func speech(_ seconds: Double, level: Float) -> [Float] {
        tone(seconds, level: level).enumerated().map { $0.offset % 4_000 < 2_400 ? $0.element : $0.element / 50 }
    }

    /// Seeded white noise, so a run repeats.
    private func hiss(_ seconds: Double, level: Float, seed: UInt32 = 1) -> [Float] {
        var state = seed
        return (0..<Int(seconds * 16_000)).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return level * (Float(state >> 16) / 32_767.5 - 1)
        }
    }

    private func quiet(_ seconds: Double) -> [Float] { [Float](repeating: 0, count: Int(seconds * 16_000)) }

    private func silent(_ spans: (Double, Double)..., in audio: [Float]) -> [Bool] {
        SilentSpans.silent(spans.map { (start: $0.0, end: $0.1) }, in: audio)
    }

    @Test func flagsSilenceAtTheEndStartAndMiddle() {
        #expect(silent((0, 2), (3, 5), in: speech(2, level: 0.3) + quiet(40)) == [false, true])
        #expect(silent((0, 2), (3, 5), in: quiet(3) + speech(2, level: 0.3)) == [true, false])
        let gap = speech(2, level: 0.3) + quiet(4) + speech(2, level: 0.3)
        #expect(silent((0, 2), (3, 5), (6, 8), in: gap) == [false, true, false])
    }

    @Test func faintHissUnderLoudSpeechIsSilence() {
        #expect(silent((0, 2), (3, 5), in: speech(2, level: 0.3) + hiss(4, level: 0.001)) == [false, true])
    }

    @Test func aSpeakerFarBelowALoudNoiseButAboveTheFloorIsKept() {
        // 40 dB under the noise, far below the trimmer's relative level.
        #expect(silent((3, 5), in: tone(1, level: 0.6) + quiet(2) + speech(2, level: 0.006)) == [false])
    }

    @Test func aVeryQuietRecordingKeepsItsSpeech() {
        #expect(silent((0, 2), (3, 5), in: speech(2, level: 0.001) + quiet(4)) == [false, true])
    }

    @Test func aQuietSpeakerLongAfterALoudOneIsKept() {
        // A peak of 0.0014 is an RMS of 0.001, under the trimmer's floor.
        let audio = speech(2, level: 0.3) + quiet(20) + speech(3, level: 0.0014)
        #expect(silent((0, 2), (8, 10), (22, 25), in: audio) == [false, true, false])
    }

    @Test func hissThatDriftsByTwiceIsKept() {
        // Uneven noise keeps an invented line rather than risk speech.
        let drift = hiss(6, level: 0.001).enumerated().map { $0.element * (1 + Float($0.offset) / 96_000) }
        #expect(silent((0, 2), (3, 7), in: speech(2, level: 0.3) + drift) == [false, false])
    }

    @Test func aClickOrACoughInQuietAudioKeepsTheSpan() {
        let click = hiss(2, level: 0.0003) + hiss(0.01, level: 0.003) + hiss(2, level: 0.0003)
        let cough = hiss(2, level: 0.0003) + hiss(0.3, level: 0.003) + hiss(2, level: 0.0003)
        #expect(silent((0, 2), (3, 5), in: speech(2, level: 0.3) + click) == [false, false])
        #expect(silent((0, 2), (3, 5), in: speech(2, level: 0.3) + cough) == [false, false])
    }

    @Test func aSpanWithTooFewFramesIsKept() {
        #expect(silent((0, 1), in: quiet(0.19)) == [false])
        #expect(silent((0, 1), in: quiet(0.2)) == [true])
    }

    @Test func allZeroAudioIsSilent() {
        #expect(silent((0, 2), (5, 7), in: quiet(10)) == [true, true])
        #expect(silent((0, 2), (3, 4), in: []) == [false, false])
    }

    @Test func aSpanOverlappingSpeechOrNearItIsKept() {
        let audio = speech(2, level: 0.3) + quiet(4) + speech(2, level: 0.3)
        // The first and last spans claim the rest of the speech.
        #expect(silent((0, 2), (1.9, 4), (2.4, 4), (4, 5.6), (2.6, 5.4), (6, 8), in: audio) == [false, false, false, false, true, false])
    }

    @Test func speechInTheLastPartialFrameCounts() {
        #expect(silent((1.6, 2), in: quiet(2) + [Float](repeating: 0.3, count: 40)) == [false])
    }

    @Test func invalidOrEmptyTimesAreKept() {
        let flags = silent((.nan, 1), (0, .infinity), (3, 3), (4, 2), in: quiet(10))
        #expect(flags == [false, false, false, false])
    }

    @Test func timesPastTheEndAreClampedToTheAudio() {
        let audio = speech(2, level: 0.3) + quiet(2)
        #expect(silent((1, 30), (3, 30), (-5, 1), in: audio) == [false, true, false])
    }

    @Test func aSpanStartingAMarginPastTheEndIsSilent() {
        // Times Whisper gave on real recordings of these lengths.
        #expect(silent((0, 50.4), (66.36, 66.38), in: speech(50.4, level: 0.3)) == [false, true])
        #expect(silent((0, 8.3), (17.3, 26.1), in: speech(8.3, level: 0.3)) == [false, true])
        let audio = speech(2, level: 0.3) + quiet(2)
        #expect(silent((0, 2), (4.49, 6), (4.5, 6), (1e30, 2e30), in: audio) == [false, false, true, true])
    }

    /// Speech-like bursts with energy up where speech has it, not only at its pitch.
    private func voice(_ seconds: Double, level: Float) -> [Float] {
        (0..<Int(seconds * 16_000)).map { i in
            let t = Float(i) * 2 * .pi / 16_000
            let value = level * (sin(220 * t) + sin(700 * t) + sin(2_200 * t))
            return i % 4_000 < 2_400 ? value : value / 50
        }
    }

    private func hum(_ frequency: Float, _ seconds: Double, level: Float) -> [Float] {
        (0..<Int(seconds * 16_000)).map { level * sin(Float($0) * 2 * .pi * frequency / 16_000) }
    }

    /// White noise through Paul Kellet's three-pole pinking filter.
    private func pink(_ seconds: Double, level: Float) -> [Float] {
        var state: (Float, Float, Float) = (0, 0, 0)
        return hiss(seconds, level: level).map { white in
            state.0 = 0.99765 * state.0 + white * 0.0990460
            state.1 = 0.96300 * state.1 + white * 0.2965164
            state.2 = 0.57000 * state.2 + white * 1.0526913
            return (state.0 + state.1 + state.2 + white * 0.1848) / 3
        }
    }

    /// Loud speech, then quiet speech from 6 to 9 s, all of it over `bed`.
    private func quietSpeech(level: Float, over bed: [Float]) -> [Float] {
        zip(speech(2, level: 0.3) + quiet(4) + voice(3, level: level) + quiet(2), bed).map(+)
    }

    @Test func quietSpeechOverAnOffsetOrAHumIsKept() {
        let offset = [Float](repeating: 0.002, count: 11 * 16_000)
        for bed in [offset, hum(50, 11, level: 0.0021), hum(60, 11, level: 0.0021), hum(120, 11, level: 0.0021)] {
            #expect(silent((0, 2), (6, 9), in: quietSpeech(level: 0.0008, over: bed)) == [false, false])
        }
    }

    @Test func noiseHumOrAnOffsetAloneIsSilent() {
        let beds = [
            hiss(6, level: 0.002), [Float](repeating: 0.002, count: 6 * 16_000),
            hum(50, 6, level: 0.002), hum(60, 6, level: 0.002), hum(120, 6, level: 0.002),
        ]
        for bed in beds {
            #expect(silent((0, 2), (3, 7), in: speech(2, level: 0.3) + bed) == [false, true])
        }
    }

    @Test func pinkNoiseIsKept() {
        // Its low end makes the frame levels uneven, so a line invented over it stays.
        #expect(silent((0, 2), (3, 7), in: speech(2, level: 0.3) + pink(6, level: 0.002)) == [false, false])
    }

    @Test(arguments: [6.0, 10])
    func speechJustOverHissIsKept(decibels: Double) {
        let bed = hiss(11, level: 0.0006)
        // Uniform noise has an RMS of its level over root 3, and three sines one of their level times root 1.5.
        let level = Float(0.0006 / 3.0.squareRoot() * pow(10, decibels / 20) / 1.5.squareRoot())
        #expect(silent((0, 2), (6, 9), in: quietSpeech(level: level, over: bed)) == [false, false])
    }

    @Test(arguments: [1.0, 10, 30], [UInt32(1), 2, 3, 4, 5])
    func whiteHissAloneIsSilent(seconds: Double, seed: UInt32) {
        let audio = speech(2, level: 0.3) + hiss(seconds + 2, level: 0.002, seed: seed)
        #expect(silent((0, 2), (3, 3 + seconds), in: audio) == [false, true])
    }

    @Test(arguments: [-3.0, -2, -1, 1, 2, 3])
    func aShortWordTimedWronglyIsKept(error: Double) {
        let audio = speech(2, level: 0.3) + quiet(8) + speech(0.4, level: 0.05) + quiet(11.6) + speech(2, level: 0.3)
        #expect(silent((0, 2), (10 + error, 10.4 + error), (22, 24), in: audio) == [false, false, false])
    }

    @Test func aLastWordTimedPastTheEndIsKept() {
        let audio = speech(2, level: 0.3) + quiet(2) + speech(0.4, level: 0.05)
        #expect(silent((0, 2), (5, 5.4), in: audio) == [false, false])
    }

    @Test func aSpeechTailAPreviousSpanMissedDoesNotKeepALaterLine() {
        // A real recording: speech to about 10 s, the line for it ending at 8.6 s, then zeros and an invented line.
        let audio = speech(10, level: 0.3) + quiet(42.1)
        #expect(silent((3.6, 8.6), (40.8, 49.6), in: audio) == [false, true])
    }

    @Test func unclaimedSoundCountsOnlyWithinTheTimingError() {
        /// A short sound at `time` s in 24 s of zeros, next to a span from 10 to 11 s.
        func sound(at time: Double) -> [Bool] {
            silent((10, 11), in: quiet(time) + speech(0.1, level: 0.05) + quiet(23.9 - time))
        }
        #expect(sound(at: 7.0) == [false])
        #expect(sound(at: 6.8) == [true])
        #expect(sound(at: 13.8) == [false])
        #expect(sound(at: 14.1) == [true])
    }

    @Test func anEarlyInventedLineFarFromTheSpeechIsDropped() {
        #expect(silent((0, 1), in: quiet(8) + speech(2, level: 0.3)) == [true])
    }

    @Test func twoInventedLinesInOnePauseAreDropped() {
        let audio = speech(2, level: 0.3) + quiet(20) + speech(2, level: 0.3)
        #expect(silent((0, 2), (6, 8), (12, 14), (22, 24), in: audio) == [false, true, true, false])
    }

    @Test func soundThePreviousSpanClaimsDoesNotKeepALineAfterIt() {
        let audio = speech(8.3, level: 0.3)
        #expect(silent((0, 8.3), (17.3, 26.1), in: audio) == [false, true])
        // With no neighbor it still goes: the speech ended too long before it to be its own.
        #expect(silent((17.3, 26.1), in: audio) == [true])
    }

    @Test func spansOutOfOrderOrOverlappingDropNoMore() {
        let audio = speech(2, level: 0.3) + quiet(20) + speech(2, level: 0.3)
        #expect(silent((22, 24), (12, 14), (0, 2), (6, 8), in: audio) == [false, true, false, true])
        // A span with invalid times claims nothing.
        #expect(silent((0, .nan), (4, 6), in: audio) == [false, false])
        #expect(silent((6, 14), (7, 8), (0, 2), (22, 24), in: audio) == [true, true, false, false])
    }

    private func segment(_ start: Float, _ end: Float, _ word: String, token: Int) -> TranscriptionSegment {
        TranscriptionSegment(
            start: start, end: end, text: "<|0.00|> \(word)<|2.00|>", tokens: [100, token, 101],
            words: [WordTiming(word: " \(word)", tokens: [token], start: start, end: end, probability: 1)])
    }

    private func heard(_ results: [TranscriptionResult], samples: [Float]) -> (text: String, words: [MouthtypeCore.WordTiming]) {
        let vocabulary = [1: " hello", 2: " thanks", 3: " again", 4: " (", 5: ".", 6: " ", 8: "\u{FFFD}", 9: "\u{FFFD}"]
        return WhisperEngine.heard(results, samples: samples, firstSpecialToken: 100) { $0.compactMap { vocabulary[$0] }.joined() }
    }

    private func result(_ text: String, _ segments: [TranscriptionSegment]) -> TranscriptionResult {
        TranscriptionResult(text: text, segments: segments, language: "en", timings: TranscriptionTimings())
    }

    @Test func rebuiltTextAndWordsAgreeWhenASegmentIsSilent() {
        let audio = speech(2, level: 0.3) + quiet(4) + speech(2, level: 0.3)
        let segments = [segment(0, 2, "hello", token: 1), segment(3, 5, "thanks", token: 2), segment(6, 8, "again", token: 3)]
        let output = heard([result("hello thanks again", segments)], samples: audio)
        #expect(output.text == "hello again")
        #expect(output.words.map(\.word) == ["hello", "again"])
    }

    @Test func textIsUntouchedWhenNothingIsDropped() {
        let output = heard([result("Hello,  as decoded", [segment(0, 2, "hello", token: 1)])], samples: speech(2, level: 0.3))
        #expect(output.text == "Hello,  as decoded")
        #expect(output.words.map(\.word) == ["hello"])
    }

    @Test func everythingDroppedLeavesNoText() {
        let output = heard([result("thanks", [segment(0, 2, "thanks", token: 2)])], samples: quiet(4))
        #expect(output.text == "")
        #expect(output.words.isEmpty)
    }

    @Test func aResultLeftWithNothingAddsNoSpace() {
        let results = [
            result("hello", [segment(0, 2, "hello", token: 1)]), result("thanks", [segment(3, 5, "thanks", token: 2)]),
            result("again", [segment(6, 8, "again", token: 3)]),
        ]
        #expect(heard(results, samples: speech(2, level: 0.3) + quiet(4) + speech(2, level: 0.3)).text == "hello again")
    }

    /// A short word at 10 s in a 20 s pause between two stretches of loud speech.
    private func wordInAPause(level: Float, noise: Float = 0) -> [Float] {
        let audio = speech(2, level: 0.3) + quiet(8) + voice(0.4, level: level) + quiet(11.6) + speech(2, level: 0.3)
        return zip(audio, hiss(24, level: noise)).map(+)
    }

    @Test(arguments: [(11.3, 11.8, 12.5, 12.9), (8.2, 8.7, 7.1, 7.5), (11.2, 17, 12.5, 12.9)])
    func anInventedLineClaimsNoWordsAudio(times: (Double, Double, Double, Double)) {
        let flags = silent((0, 2), (times.0, times.1), (times.2, times.3), (22, 24), in: wordInAPause(level: 0.05))
        #expect(flags[2] == false)
    }

    // A voice peaks at about 2.5 times its level: -52 and -56 dBFS.
    @Test(arguments: [Float(0.001), 0.00063], [-3.0, -2, -1, 1, 2, 3])
    func aQuietWordWithLooseTimingIsKept(level: Float, error: Double) {
        for noise in [Float(0), 0.0001] {
            let audio = wordInAPause(level: level, noise: noise)
            #expect(silent((0, 2), (10 + error, 10.4 + error), (22, 24), in: audio) == [false, false, false])
        }
    }

    @Test func unclaimedPiecesAreEachTestedAlone() {
        // Two noise levels with a line's claim between them: together they would look like speech.
        let audio = speech(2, level: 0.3) + hiss(4, level: 0.0005) + speech(2, level: 0.3) + hiss(4, level: 0.002)
        #expect(silent((0, 2), (3.5, 4.5), (6, 8), (9, 10), in: audio) == [false, true, false, true])
    }

    @Test func quietSpeechOverAnOffsetAndHissIsKept() {
        // Speech peaking at -56.5 dBFS, hiss 14 dB under that peak.
        let bed = hiss(11, level: 0.0003).map { $0 + 0.002 }
        #expect(silent((0, 2), (6, 9), in: quietSpeech(level: 0.00052, over: bed)) == [false, false])
    }

    private func word(_ text: String, _ tokens: [Int]) -> WordTiming {
        WordTiming(word: text, tokens: tokens, start: 0, end: 1, probability: 1)
    }

    private func segment(_ start: Float, tokens: [Int], words: [WordTiming]) -> TranscriptionSegment {
        TranscriptionSegment(start: start, end: start + 2, text: "", tokens: tokens, words: words)
    }

    @Test(arguments: [false, true])
    func wordsDealtToTheNeighboringSegmentFollowTheirTokens(droppedFirst: Bool) {
        // WhisperKit can deal a segment the next one's first word. Either side of the boundary may be the one dropped.
        let speechFirst = speech(2, level: 0.3) + quiet(6)
        let samples = droppedFirst ? Array(speechFirst.reversed()) : speechFirst
        let first = droppedFirst ? 2 : 1
        let second = droppedFirst ? 1 : 2
        let segments = [
            segment(0, tokens: [first], words: [word("first", [first]), word("second", [second])]),
            segment(5, tokens: [second], words: []),
        ]
        let output = heard([result("unused", segments)], samples: samples)
        #expect(output.text == "hello")
        #expect(output.words.map(\.word) == [droppedFirst ? "second" : "first"])
    }

    @Test func aWordMergedAcrossSegmentsIsCutToTheKeptTokens() {
        let segments = [
            segment(0, tokens: [1, 4], words: [word(" hello", [1]), word(" ( thanks", [4, 2])]),
            segment(5, tokens: [2, 5], words: [word(".", [5])]),
        ]
        let output = heard([result("unused", segments)], samples: speech(2, level: 0.3) + quiet(6))
        #expect(output.text == "hello (")
        #expect(output.words.map(\.word) == ["hello", "("])
    }

    private func heardAfterADrop(_ tokens: [Int], _ words: [WordTiming]) -> (text: String, words: [MouthtypeCore.WordTiming]) {
        let segments = [segment(0, tokens: tokens, words: words), segment(5, tokens: [2], words: [word(" thanks", [2])])]
        return heard([result("unused", segments)], samples: speech(2, level: 0.3) + quiet(6))
    }

    @Test func anEmptyWordIsSkippedAndLeavesNoDoubleSpace() {
        let output = heardAfterADrop([1, 6, 3], [word(" hello", [1]), word(" ", [6]), word(" again", [3])])
        #expect(output.text == "hello again")
        #expect(output.words.map(\.word) == ["hello", "again"])
    }

    @Test func aCharacterSplitByADropIsRemoved() {
        // Tokens 8 and 9 are the two halves of one character, and only the first half's segment is kept.
        let segments = [
            segment(0, tokens: [1, 8], words: [word(" hello", [1]), word("\u{5B57}", [8, 9])]),
            segment(5, tokens: [9], words: []),
        ]
        let output = heard([result("unused", segments)], samples: speech(2, level: 0.3) + quiet(6))
        #expect(output.text == "hello")
        #expect(output.words.map(\.word) == ["hello"])
    }

    @Test func aWordWithNoTokensIsNotKeptAfterADrop() {
        let output = heardAfterADrop([1], [word(" hello", [1]), word(" ghost", [])])
        #expect(output.words.map(\.word) == ["hello"])
    }
}
