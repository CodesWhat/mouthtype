import Foundation
import Testing

@testable import MouthtypeCore
@testable import mouthtype_bench

@Suite struct QuietEvalTests {
    private static let rate = 16_000

    private static func silence(_ seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * Double(rate)))
    }

    private static func tone(_ seconds: Double, _ amplitude: Float) -> [Float] {
        (0..<Int(seconds * Double(rate))).map { amplitude * Float(sin(Double($0) * 2 * .pi * 220 / Double(rate))) }
    }

    /// Half a second of nothing, one second of tone, half a second of nothing.
    private static func take(_ amplitude: Float) -> [Float] {
        silence(0.5) + tone(1, amplitude) + silence(0.5)
    }

    private static func clip(_ text: String = "hello there", shouldType: Bool = true, speech: Range<Int>? = 8_000..<24_000) -> QuietClip {
        QuietClip(
            file: "clip.wav", case: "level", synthetic: true, noise: "none", text: text, shouldType: shouldType,
            speechStart: speech?.lowerBound, speechEnd: speech?.upperBound)
    }

    private static func hearing(
        _ text: String, words: [WordTiming] = [], check: QuietHearing.SpeechCheck? = nil, decoded: String? = nil,
        spans: [QuietHearing.Span] = []
    ) -> QuietHearing {
        QuietHearing(
            transcription: Transcription(text: text, words: words, processingSeconds: 0, engineID: "stub"), speechCheck: check,
            decodedText: decoded, spans: spans)
    }

    private static func run(_ samples: [Float], _ clip: QuietClip, _ hearing: QuietHearing) async -> QuietOutcome {
        await QuietEval.run(clip: clip, samples: samples, engine: "stub") { _ in hearing }
    }

    @Test func aTakeUnderTheTrimmerNeverReachesTheEngine() async {
        let outcome = await QuietEval.run(clip: Self.clip(), samples: Self.take(0.001), engine: "stub") { _ in
            Issue.record("the engine ran")
            return Self.hearing("hello there")
        }
        #expect(outcome.stage == .trimmedToNothing)
        #expect(outcome.ended == .trimmedToNothing)
        #expect(outcome.edits == 2)
        #expect(outcome.levels.loudestFrame < outcome.levels.trimThreshold)
    }

    @Test func theEngineGetsTheTrimmedTake() async {
        let samples = Self.take(0.1)
        let expected = SilenceTrimmer.trim(samples).samples
        #expect(expected.count < samples.count)
        let outcome = await QuietEval.run(clip: Self.clip(), samples: samples, engine: "stub") { audio in
            #expect(audio == expected)
            return Self.hearing("Hello there.")
        }
        #expect(outcome.stage == .delivered)
        #expect(outcome.text == "Hello there.")
        #expect(outcome.edits == 0)
        #expect(outcome.referenceWords == 2)
    }

    @Test func aClickThatTrimsAwayTheSpeechIsReportedAsTheTrim() async {
        let click = [Float](repeating: 0.7, count: 160)
        let samples = Self.silence(0.3) + click + Self.silence(1.5) + Self.tone(1, 0.002)
        let speech = (samples.count - Self.rate)..<samples.count
        let outcome = await Self.run(samples, Self.clip(speech: speech), Self.hearing(""))
        #expect(outcome.stage == .trimmedSpeech)
        #expect(outcome.ended == .engineEmpty)
        #expect(outcome.speechCutMs == 1_000)
    }

    @Test func aDeliveredTakeThatLostSpeechKeepsBothFacts() async {
        let samples = Self.take(0.1)
        let outcome = await Self.run(samples, Self.clip(speech: 0..<samples.count), Self.hearing("hello"))
        #expect(outcome.stage == .trimmedSpeech)
        #expect(outcome.delivered)
        #expect(outcome.edits == 1)
    }

    @Test func theVoiceActivityCheckIsReported() async {
        let check = QuietHearing.SpeechCheck(heard: false, maxProbability: 0.2, threshold: 0.5)
        let outcome = await Self.run(Self.take(0.1), Self.clip(), Self.hearing("", check: check))
        #expect(outcome.stage == .voiceActivity)
        #expect(outcome.speechCheck == check)
    }

    @Test func linesTheSilentSpanFilterRemovedAreReported() async {
        let span = QuietHearing.Span(
            start: 0, end: 1, text: "thank you", silent: true, loudestFrame: 0, threshold: 0.003, noSpeechProbability: 0,
            averageLogProbability: 0)
        let outcome = await Self.run(Self.take(0.1), Self.clip(), Self.hearing("", decoded: "thank you", spans: [span]))
        #expect(outcome.stage == .silentSpans)
        #expect(outcome.decodedText == "thank you")
    }

    @Test func anEngineWithNoTextIsReported() async {
        let outcome = await Self.run(Self.take(0.1), Self.clip(), Self.hearing("", decoded: ""))
        #expect(outcome.stage == .engineEmpty)
    }

    /// About -47.5 dBFS: over the trimmer's floor and under the voiced floor. It never rises or falls, so it isn't soft speech.
    @Test func steadySoundBetweenTheTwoFloorsIsDroppedByTheGuard() async {
        let outcome = await Self.run(Self.take(0.006), Self.clip(), Self.hearing("hello there"))
        #expect(outcome.stage == .guarded)
        #expect(outcome.engineText == "hello there")
        #expect(outcome.voicedMs < outcome.minVoicedMs)
        #expect(outcome.levels.loudestFrame >= outcome.levels.trimThreshold)
        #expect(outcome.text.isEmpty)
        #expect(outcome.edits == 2)
    }

    /// The cue rule only drops a word that starts in the first quarter second of the take, not of the trimmed audio.
    @Test func wordTimesAreMovedBackOntoTheWholeTake() async {
        let words = [
            WordTiming(word: "tink", start: 0.1, end: 0.2, confidence: 0.2),
            WordTiming(word: "hello", start: 0.5, end: 0.8, confidence: 0.9),
        ]
        let outcome = await Self.run(Self.take(0.1), Self.clip(), Self.hearing("tink hello", words: words))
        #expect(outcome.text == "tink hello")
    }

    @Test func anEngineErrorIsKept() async {
        struct Broken: Error {}
        let outcome = await QuietEval.run(clip: Self.clip(), samples: Self.take(0.1), engine: "stub") { _ in throw Broken() }
        #expect(outcome.stage == .failed)
        #expect(outcome.error != nil)
    }

    @Test func wordsTypedFromAClipThatShouldNotTypeAreCounted() async {
        let outcome = await Self.run(Self.take(0.1), Self.clip(shouldType: false), Self.hearing("turn it up"))
        #expect(outcome.delivered)
        #expect(outcome.referenceWords == 0)
        #expect(outcome.edits == 3)
    }

    @Test func spanNumbersCarryTheFiltersOwnVerdict() {
        let audio = Self.tone(1, 0.1) + Self.silence(3)
        let times = [(start: 0.0, end: 1.0), (start: 2.5, end: 3.5), (start: Double.nan, end: 1.0)]
        let spans = QuietProbe.spanNumbers(times, in: audio)
        #expect(spans.map(\.silent) == SilentSpans.silent(times, in: audio))
        #expect(spans[0].loudestFrame > spans[0].threshold)
        #expect(spans[1].loudestFrame == 0)
        #expect(spans[1].flatRatio == nil)
        #expect(spans[2].loudestFrame == 0)
    }

    @Test func theManifestReadsTheScriptsKeys() throws {
        let json = """
            {"version": 1, "seed": 7, "clips": [{"file": "a.wav", "case": "noise", "synthetic": true, "level_dbfs": null,
            "noise": "hiss", "snr_db": null, "text": "", "should_type": false, "speech_start": null, "peak_dbfs": -40.5,
            "loudest_frame_dbfs": -52.1, "p90_frame_dbfs": -55.0}]}
            """
        let clip = try #require(try QuietManifest.decode(Data(json.utf8)).clips.first)
        #expect(clip.case == "noise")
        #expect(clip.shouldType == false)
        #expect(clip.peakDbfs == -40.5)
        #expect(clip.p90FrameDbfs == -55)
    }

    @Test func theSummaryListsNoiseThatTypedAndCountsDroppedWords() async {
        var noiseClip = Self.clip("", shouldType: false, speech: nil)
        noiseClip.case = "noise"
        noiseClip.file = "noise-hiss.wav"
        let typed = await Self.run(Self.take(0.1), noiseClip, Self.hearing("thank you"))
        let dropped = await Self.run(Self.take(0.001), Self.clip(), Self.hearing(""))
        let summary = QuietEvalReport.markdown([typed, dropped])
        #expect(summary.contains("stub: 1 of 1 clips typed text"))
        #expect(summary.contains("noise-hiss.wav: \"thank you\""))
        #expect(summary.contains("| 0/1 | 100.0% |"))
    }
}
