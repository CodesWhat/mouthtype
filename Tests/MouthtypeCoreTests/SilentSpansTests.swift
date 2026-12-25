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
    private func hiss(_ seconds: Double, level: Float) -> [Float] {
        var state: UInt32 = 1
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

    @Test func slowlyDriftingHissIsSilent() {
        let drift = hiss(6, level: 0.001).enumerated().map { $0.element * (1 + Float($0.offset) / 96_000) }
        #expect(silent((3, 7), in: speech(2, level: 0.3) + drift) == [true])
    }

    @Test func aClickOrACoughInQuietAudioKeepsTheSpan() {
        let click = hiss(2, level: 0.0003) + hiss(0.01, level: 0.003) + hiss(2, level: 0.0003)
        let cough = hiss(2, level: 0.0003) + hiss(0.3, level: 0.003) + hiss(2, level: 0.0003)
        #expect(silent((3, 5), in: speech(2, level: 0.3) + click) == [false])
        #expect(silent((3, 5), in: speech(2, level: 0.3) + cough) == [false])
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
        let audio = speech(2, level: 0.3) + quiet(2)
        #expect(silent((1, 30), (3, 30), (-5, 1), in: audio) == [false, true, false])
    }

    @Test func aSpanStartingAMarginPastTheEndIsSilent() {
        // Times Whisper gave on real recordings of these lengths.
        #expect(silent((66.36, 66.38), in: speech(50.4, level: 0.3)) == [true])
        #expect(silent((17.3, 26.1), in: speech(8.3, level: 0.3)) == [true])
        let audio = speech(2, level: 0.3) + quiet(2)
        #expect(silent((4.49, 6), (4.5, 6), (1e30, 2e30), in: audio) == [false, true, true])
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
        let audio = speech(2, level: 0.3) + quiet(4) + speech(2, level: 0.3)
        let segments = [segment(0, 2, "hello", token: 1), segment(3, 5, "thanks", token: 2), segment(6, 8, "again", token: 3)]
        let output = heard([result("hello thanks again", segments)], samples: audio)
        #expect(output.text == "hello again")
        #expect(output.segments.flatMap { $0.words ?? [] }.map(\.word) == [" hello", " again"])
    }

    @Test func textIsUntouchedWhenNothingIsDropped() {
        let output = heard([result("Hello,  as decoded", [segment(0, 2, "hello", token: 1)])], samples: speech(2, level: 0.3))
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
        #expect(heard(results, samples: speech(2, level: 0.3) + quiet(4) + speech(2, level: 0.3)).text == "hello again")
    }
}
