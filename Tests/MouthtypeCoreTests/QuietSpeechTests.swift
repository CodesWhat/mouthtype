import Foundation
import Testing

@testable import MouthtypeCore

@Suite struct QuietSpeechTests {
    /// -48 dBFS RMS: over the trimmer's floor and under the voiced floor.
    private static let soft: Float = 0.004

    private static func tone(_ seconds: Double, rms: Float, frequency: Float = 220) -> [Float] {
        (0..<Int(seconds * 16_000)).map { rms * Float(2).squareRoot() * sin(Float($0) * 2 * .pi * frequency / 16_000) }
    }

    private static func silence(_ seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * 16_000))
    }

    /// Evenly spread noise of this RMS, the same every run.
    private static func hiss(_ seconds: Double, rms: Float, seed: UInt64 = 1) -> [Float] {
        var state = seed
        return (0..<Int(seconds * 16_000)).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return rms * Float(3).squareRoot() * (Float(state >> 40) / Float(1 << 23) - 1)
        }
    }

    /// Bursts with gaps, as syllables have.
    private static func bursts(_ count: Int, length: Double = 0.1, rms: Float = QuietSpeechTests.soft) -> [Float] {
        [Float]((0..<count).map { _ in tone(length, rms: rms) + silence(0.1) }.joined())
    }

    private static func add(_ sound: [Float], to bed: [Float], at start: Int = 16_000) -> [Float] {
        var out = bed
        for (index, value) in sound.enumerated() where start + index < out.count { out[start + index] += value }
        return out
    }

    private static func isQuietSpeech(_ audio: [Float]) -> Bool {
        AudioFeatures.compute(samples: audio).quiet
    }

    @Test func softBurstsPass() {
        let features = AudioFeatures.compute(samples: Self.silence(0.5) + Self.bursts(5))
        #expect(features.quiet)
        #expect(abs(features.voicedMs - 500) < 1)
        #expect(features.voicedMs >= TranscriptGuard.minVoicedMs)
    }

    @Test func softBurstsOverHissPass() {
        #expect(Self.isQuietSpeech(Self.add(Self.bursts(5), to: Self.hiss(3, rms: 0.0015))))
    }

    @Test func nothingUnderTheTrimmersFloorCounts() {
        #expect(!Self.isQuietSpeech(Self.silence(0.5) + Self.bursts(5, rms: SilenceTrimmer.minimumLevel * 0.9)))
        #expect(!Self.isQuietSpeech(Self.silence(3)))
    }

    @Test(arguments: [Float(0.0032), 0.004, 0.005]) func steadyNoiseNeverCounts(rms: Float) {
        #expect(!Self.isQuietSpeech(Self.hiss(5, rms: rms)))
        #expect(!Self.isQuietSpeech(Self.silence(1) + Self.hiss(4, rms: rms)))
        for frequency in [Float(50), 60, 120] {
            #expect(!Self.isQuietSpeech(Self.tone(5, rms: rms, frequency: frequency)))
        }
    }

    /// One bump makes the take as a whole uneven. The noise around it still doesn't count.
    @Test func steadyNoiseBesideAShortSoundDoesNotCount() {
        for bed in [Self.hiss(5, rms: Self.soft), Self.tone(5, rms: Self.soft, frequency: 60)] {
            #expect(!Self.isQuietSpeech(Self.add(Self.tone(0.06, rms: 0.02), to: bed)))
            #expect(!Self.isQuietSpeech(Self.add([Float](repeating: 0.7, count: 80), to: bed)))
        }
    }

    /// The last, short window of a long run used to reach into the silence after it and stop looking flat.
    @Test func aHumBetweenSilenceDoesNotCount() {
        #expect(!Self.isQuietSpeech(Self.silence(0.5) + Self.tone(2.15, rms: Self.soft, frequency: 100) + Self.silence(0.5)))
    }

    @Test func oneSpikeInAHumDoesNotCount() {
        let audio = Self.silence(0.5) + Self.tone(2, rms: Self.soft, frequency: 100) + Self.silence(0.5)
        #expect(!Self.isQuietSpeech(Self.add(Self.tone(0.01, rms: 0.02), to: audio)))
    }

    /// A 30 Hz cycle is longer than a frame, so the frame levels swing and scattered frames stand out.
    @Test func aLowHumBetweenSilenceDoesNotCount() {
        let hum = Self.tone(3, rms: 0.0061 / Float(2).squareRoot(), frequency: 30)
        let features = AudioFeatures.compute(samples: Self.silence(0.5) + hum + Self.silence(0.5))
        #expect(!features.quiet)
        #expect(features.voicedMs == 0)
    }

    /// Soft speech may only poke over -45 dBFS, here 40 ms at a time, and pass on the hangover. Such a take sent before soft
    /// speech was counted a second time, so it isn't `quiet` and still sends.
    @Test func softSpeechThatSentBeforeStillSends() {
        let syllable = Self.tone(0.04, rms: 0.008) + Self.tone(0.06, rms: Self.soft) + Self.silence(0.1)
        let audio = Self.silence(0.5) + [Float]((0..<3).map { _ in syllable }.joined())
        let features = AudioFeatures.compute(samples: audio)
        #expect(!features.quiet)
        #expect(abs(features.voicedMs - 210) < 1)
    }

    /// A second of speech, and a short word.
    @Test(arguments: [1.0, 0.2]) func loudSpeechIsNotSoft(seconds: Double) {
        #expect(!Self.isQuietSpeech(Self.silence(0.5) + Self.tone(seconds, rms: 0.1) + Self.silence(0.5)))
    }

    /// A frame exactly on the trimmer's floor comes out just under it in `Float`, and not in `Double`.
    @Test func theGuardHoldsTheSameLevelAsTheTrimmer() throws {
        func level(_ seconds: Double, _ value: Float) -> [Float] {
            [Float](repeating: value, count: Int(seconds * 16_000))
        }
        let gap = level(0.5, 0.0015)
        let onFloor = level(0.15, SilenceTrimmer.minimumLevel)
        let loud = level(0.05, 0.1)
        let soft = level(0.1, Self.soft) + gap
        let audio = [gap, onFloor, gap, loud, gap, soft, soft, soft].flatMap { $0 }
        let features = AudioFeatures.compute(samples: audio)
        let range = try #require(SilenceTrimmer.voicedRange(audio))
        // The trimmer holds the loud burst's level and cuts the soft bursts, so the guard must not count them.
        #expect(range.upperBound < audio.count - soft.count * 3)
        #expect(!features.quiet)
        #expect(abs(features.voicedMs - 80) < 1)
    }

    /// The click is loud enough to have set the floor for the whole take.
    @Test func aClickDoesNotVetoSoftSpeechInRoomNoise() {
        let audio = Self.add(Self.bursts(5), to: Self.hiss(3, rms: 0.0015))
        #expect(Self.isQuietSpeech(Self.add(Self.tone(0.01, rms: 0.1), to: audio, at: 3_200)))
    }

    @Test func aShortLoudSoundDoesNotTrimAwaySpeechTheQuietGuardCounts() throws {
        let before = Self.silence(0.5) + Self.tone(0.05, rms: 0.12, frequency: 200) + Self.silence(1)
        let audio = before + Self.bursts(3)
        try #require(Self.isQuietSpeech(audio))
        let range = try #require(SilenceTrimmer.voicedRange(audio))
        #expect(range.lowerBound < before.count && range.upperBound == audio.count)

        let noiseOnly = before + Self.silence(0.6)
        #expect(SilenceTrimmer.voicedRange(noiseOnly)?.upperBound == 14_400)
    }

    /// Three runs of 50 ms are exactly the guard's 150 ms.
    @Test func justEnoughSoftSpeechPasses() {
        #expect(Self.isQuietSpeech(Self.silence(0.5) + Self.bursts(3, length: 0.05)))
    }

    @Test func clicksDoNotCount() {
        #expect(!Self.isQuietSpeech(Self.silence(0.5) + Self.bursts(10, length: 0.04)))
    }

    @Test func aTakeTooShortToJudgeDoesNotCount() {
        #expect(!Self.isQuietSpeech(Self.tone(0.19, rms: Self.soft)))
    }

    /// The mic hears the start cue at the top of a take, and a model reads it as a word.
    @Test(arguments: [Float(1), 0.5, 0.3, 0.1, 0.05]) func theStartCueAloneDoesNotPass(gain: Float) throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MouthtypeMac/Resources/Sounds/Click/start.wav")
        let cue = try AudioLoading.loadSamples(from: url).map { $0 * gain }
        for bed in [Self.silence(2), Self.hiss(2, rms: 0.0018), Self.hiss(2, rms: Self.soft)] {
            let features = AudioFeatures.compute(samples: Self.add(cue, to: bed, at: 320))
            #expect(!features.quiet)
            #expect(features.voicedMs < TranscriptGuard.minVoicedMs)
        }
    }

    /// A take the guard already passes keeps the count it had.
    @Test func aTakeThatPassesAlreadyIsLeftAlone() {
        let audio = Self.silence(0.5) + Self.tone(1, rms: 0.1) + Self.silence(0.3) + Self.bursts(5)
        let features = AudioFeatures.compute(samples: audio)
        #expect(!features.quiet)
        // The loud second and its 30 ms hangover; the soft bursts are under today's floor.
        #expect(abs(features.voicedMs - 1_030) < 1)
    }
}
