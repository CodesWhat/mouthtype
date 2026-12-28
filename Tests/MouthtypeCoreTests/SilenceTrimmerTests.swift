// Adapted from Parrot (https://github.com/humanitas-labs/parrot, 0eb4708), MIT License, Copyright (c) 2026 Humanitas Labs.
import Foundation
import Testing
@testable import MouthtypeCore

@Suite struct SilenceTrimmerTests {
    private func tone(_ seconds: Double, level: Float) -> [Float] {
        (0..<Int(seconds * 16_000)).map { level * sin(Float($0) * 2 * .pi * 220 / 16_000) }
    }

    private func noise(_ seconds: Double, level: Float) -> [Float] {
        var generator = SystemRandomNumberGenerator()
        return (0..<Int(seconds * 16_000)).map { _ in Float.random(in: -level...level, using: &generator) }
    }

    @Test func cutsQuietEdgesAndKeepsMargins() throws {
        let audio = noise(1.0, level: 0.002) + tone(2.0, level: 0.3) + noise(2.0, level: 0.002)
        let trimmed = SilenceTrimmer.trim(audio)
        let expected = 2.0 + SilenceTrimmer.leadMargin + SilenceTrimmer.trailMargin
        #expect(abs(Double(trimmed.samples.count) / 16_000 - expected) < 0.02)
        let range = try #require(SilenceTrimmer.voicedRange(audio))
        #expect(abs(Double(range.lowerBound) / 16_000 - (1.0 - SilenceTrimmer.leadMargin)) < 0.02)
    }

    @Test func reportsMillisecondsTrimmedFromTheHead() {
        let audio = noise(1.0, level: 0.002) + tone(2.0, level: 0.3) + noise(2.0, level: 0.002)
        let trimmed = SilenceTrimmer.trim(audio)
        #expect(abs(trimmed.headTrimmedMs - 750) < 20)
        let tail = 2000 - 350.0
        #expect(abs(trimmed.tailTrimmedMs - tail) < 20)
    }

    @Test func keepsAudioWithNothingAboveTheFloor() {
        let silence = noise(2.0, level: 0.001)
        #expect(SilenceTrimmer.trim(silence).samples == silence)
        #expect(SilenceTrimmer.trim(silence).headTrimmedMs == 0)
        #expect(SilenceTrimmer.trim([]).samples == [])
    }

    @Test func leavesSpeechToTheEdgesAlone() {
        let speech = tone(1.0, level: 0.3)
        let trimmed = SilenceTrimmer.trim(speech)
        #expect(trimmed.samples.count == speech.count)
        #expect(trimmed.headTrimmedMs == 0)
    }

    @Test func keepsQuietWordsBetweenLoudOnes() throws {
        // A soft word in the middle is inside the kept range whatever its level.
        let audio = noise(0.5, level: 0.001) + tone(0.5, level: 0.3) + tone(0.5, level: 0.004) + tone(0.5, level: 0.3) + noise(0.5, level: 0.001)
        let range = try #require(SilenceTrimmer.voicedRange(audio))
        #expect(range.lowerBound <= 8_000)
        #expect(range.upperBound >= 32_000)
    }

    @Test func noiseLoudEnoughToHideSpeechLeavesTheCaptureWhole() {
        // Noise above 5% of the peak counts as voiced, so nothing is cut.
        let audio = noise(1.0, level: 0.05) + tone(1.0, level: 0.3) + noise(1.0, level: 0.05)
        #expect(SilenceTrimmer.trim(audio).samples.count == audio.count)
    }

    @Test func trimmingToAGivenRangeDoesNotRescan() throws {
        let audio = noise(1.0, level: 0.002) + tone(2.0, level: 0.3) + noise(1.0, level: 0.002)
        let range = try #require(SilenceTrimmer.voicedRange(audio))
        let viaRange = SilenceTrimmer.trim(audio, to: range)
        #expect(viaRange == SilenceTrimmer.trim(audio))
        // A range voicedRange would never return is used as given, so no second scan happens.
        let custom = 100..<1_100
        let forced = SilenceTrimmer.trim(audio, to: custom)
        #expect(forced.samples == Array(audio[custom]))
        #expect(forced.headTrimmedMs == 100.0 * 1000 / 16_000)
        #expect(SilenceTrimmer.trim(audio, to: nil).samples == audio)
    }

    @Test func aClickDoesNotCutTheSoftSpeechAfterIt() throws {
        let click = [Float](repeating: 0.7, count: 160)
        // About -47 dBFS in stretches of 200 ms.
        let soft = [Float]((0..<4).map { _ in tone(0.2, level: 0.0063) + noise(0.1, level: 0.0005) }.joined())
        let audio = noise(0.3, level: 0.0005) + click + noise(1.5, level: 0.0005) + soft
        let range = try #require(SilenceTrimmer.voicedRange(audio))
        // The speech ends 100 ms before the end of the audio.
        #expect(range.upperBound >= audio.count - 1_600)
    }

    /// The range by the loudest frame alone, which the held level may only widen.
    private func loudestFrameRange(_ audio: [Float]) -> Range<Int>? {
        let levels = stride(from: 0, to: audio.count / 160 * 160, by: 160).map { start in
            (audio[start..<(start + 160)].reduce(Float(0)) { $0 + $1 * $1 } / 160).squareRoot()
        }
        let threshold = max(SilenceTrimmer.minimumLevel, (levels.max() ?? 0) * SilenceTrimmer.relativeLevel)
        guard let first = levels.firstIndex(where: { $0 >= threshold }), let last = levels.lastIndex(where: { $0 >= threshold })
        else { return nil }
        return max(0, first * 160 - 4_000)..<min(audio.count, (last + 1) * 160 + 5_600)
    }

    @Test func theRangeAlwaysContainsTheLoudestFrameRule() throws {
        var random = SeededRandom(state: 16)
        var wider = 0
        for _ in 0..<400 {
            var audio: [Float] = []
            for _ in 0..<Int.random(in: 1...8, using: &random) {
                // Levels spread evenly in decibels from -70 to 0, and lengths from a click to most of a second.
                let level = pow(10, Float.random(in: -3.5...0, using: &random))
                let count = Bool.random(using: &random) ? Int.random(in: 1...800, using: &random) : Int.random(in: 800...12_000, using: &random)
                audio += (0..<count).map { _ in Float.random(in: -level...level, using: &random) }
            }
            let range = SilenceTrimmer.voicedRange(audio)
            guard let old = loudestFrameRange(audio) else {
                #expect(range == nil)
                continue
            }
            let new = try #require(range)
            #expect(new.lowerBound <= old.lowerBound && new.upperBound >= old.upperBound)
            if new != old { wider += 1 }
        }
        // Otherwise the takes never told the two rules apart.
        #expect(wider > 0)
    }

    private struct SeededRandom: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Nothing here is held for 150 ms, so the bursts set the level, not the click.
    @Test func aClickDoesNotCutShortSoftBursts() throws {
        func tone(_ count: Int, rms: Float) -> [Float] {
            (0..<count).map { rms * Float(2).squareRoot() * sin(Float($0) * 2 * .pi * 220 / 16_000) }
        }
        let burst = tone(800, rms: 0.004) + [Float](repeating: 0, count: 1_600)
        let audio = tone(160, rms: 0.1) + [Float](repeating: 0, count: 16_000) + burst + burst + burst
        let range = try #require(SilenceTrimmer.voicedRange(audio))
        #expect(range.lowerBound == 0)
        #expect(range.upperBound >= audio.count - 1_600)
    }
}
