import Foundation
import Testing
import WhisperKit
import struct WhisperKit.WordTiming
@testable import MouthtypeCore

@Suite struct SilentSpansTests {
    private func tone(_ seconds: Double, level: Float) -> [Float] {
        (0..<Int(seconds * 16_000)).map { level * sin(Float($0) * 2 * .pi * 220 / 16_000) }
    }

    private func quiet(_ seconds: Double) -> [Float] { [Float](repeating: 0, count: Int(seconds * 16_000)) }

    private func silent(_ spans: (Double, Double)..., in audio: [Float]) -> [Bool] {
        SilentSpans.silent(spans.map { (start: $0.0, end: $0.1) }, in: audio)
    }

    @Test func flagsSilenceAtTheEndStartAndMiddle() {
        #expect(silent((0, 2), (3, 5), in: tone(2, level: 0.3) + quiet(40)) == [false, true])
        #expect(silent((0, 2), (3, 5), in: quiet(3) + tone(2, level: 0.3)) == [true, false])
        let gap = tone(2, level: 0.3) + quiet(4) + tone(2, level: 0.3)
        #expect(silent((0, 2), (3, 5), (6, 8), in: gap) == [false, true, false])
    }

    @Test func faintHissUnderLoudSpeechIsSilence() {
        #expect(silent((0, 2), (3, 5), in: tone(2, level: 0.3) + tone(4, level: 0.001)) == [false, true])
    }

    @Test func aSpeakerFarBelowALoudNoiseButAboveTheFloorIsKept() {
        // 40 dB under the noise, far below the trimmer's relative level.
        #expect(silent((3, 5), in: tone(1, level: 0.6) + quiet(2) + tone(2, level: 0.006)) == [false])
    }

    @Test func aVeryQuietRecordingKeepsItsSpeech() {
        #expect(silent((0, 2), (3, 5), in: tone(2, level: 0.001) + quiet(4)) == [false, true])
    }

    @Test func allZeroAudioIsSilent() {
        #expect(silent((0, 2), (5, 7), in: quiet(10)) == [true, true])
        #expect(silent((0, 2), in: []) == [true])
    }

    @Test func aSpanOverlappingSpeechOrNearItIsKept() {
        let audio = tone(2, level: 0.3) + quiet(4) + tone(2, level: 0.3)
        #expect(silent((1.9, 4), (2.4, 4), (4, 5.6), (2.6, 5.4), in: audio) == [false, false, false, true])
    }

    @Test func speechInTheLastPartialFrameCounts() {
        #expect(silent((1.6, 2), in: quiet(2) + [Float](repeating: 0.3, count: 40)) == [false])
    }

    @Test func invalidOrEmptyTimesAreKept() {
        let flags = silent((.nan, 1), (0, .infinity), (3, 3), (4, 2), in: quiet(10))
        #expect(flags == [false, false, false, false])
    }

    @Test func timesPastTheEndAreClampedToTheAudio() {
        let audio = tone(2, level: 0.3) + quiet(2)
        #expect(silent((1, 30), (3, 30), (10, 12), (-5, 1), (1e30, 2e30), in: audio) == [false, true, true, false, true])
    }

    private func segment(_ start: Float, _ end: Float, _ word: String, token: Int) -> TranscriptionSegment {
        TranscriptionSegment(
            start: start, end: end, text: "<|0.00|> \(word)<|2.00|>", tokens: [100, token, 101],
            words: [WordTiming(word: " \(word)", tokens: [token], start: start, end: end, probability: 1)])
    }

    private func heard(_ results: [TranscriptionResult], samples: [Float]) -> (text: String, segments: [TranscriptionSegment]) {
        let vocabulary = [1: " hello", 2: " thanks", 3: " again"]
        return WhisperEngine.heard(results, samples: samples, firstSpecialToken: 100) { $0.compactMap { vocabulary[$0] }.joined() }
    }

    private func result(_ text: String, _ segments: [TranscriptionSegment]) -> TranscriptionResult {
        TranscriptionResult(text: text, segments: segments, language: "en", timings: TranscriptionTimings())
    }

    @Test func rebuiltTextAndWordsAgreeWhenASegmentIsSilent() {
        let audio = tone(2, level: 0.3) + quiet(4) + tone(2, level: 0.3)
        let segments = [segment(0, 2, "hello", token: 1), segment(3, 5, "thanks", token: 2), segment(6, 8, "again", token: 3)]
        let output = heard([result("hello thanks again", segments)], samples: audio)
        #expect(output.text == "hello again")
        #expect(output.segments.flatMap { $0.words ?? [] }.map(\.word) == [" hello", " again"])
    }

    @Test func textIsUntouchedWhenNothingIsDropped() {
        let output = heard([result("Hello,  as decoded", [segment(0, 2, "hello", token: 1)])], samples: tone(2, level: 0.3))
        #expect(output.text == "Hello,  as decoded")
        #expect(output.segments.count == 1)
    }

    @Test func everythingDroppedLeavesNoText() {
        let output = heard([result("thanks", [segment(0, 2, "thanks", token: 2)])], samples: quiet(4))
        #expect(output.text == "")
        #expect(output.segments.isEmpty)
    }

    @Test func aResultLeftWithNothingAddsNoSpace() {
        let results = [
            result("hello", [segment(0, 2, "hello", token: 1)]), result("thanks", [segment(3, 5, "thanks", token: 2)]),
            result("again", [segment(6, 8, "again", token: 3)]),
        ]
        #expect(heard(results, samples: tone(2, level: 0.3) + quiet(4) + tone(2, level: 0.3)).text == "hello again")
    }
}
