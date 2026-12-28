import FluidAudio
import Foundation
import os
import WhisperKit

/// What one engine did with a take, and the numbers its gates compared, for `mouthtype-bench quiet-eval`. The app never
/// calls this. Every verdict comes from the engine's own functions.
package struct QuietHearing: Sendable, Equatable {
    /// Parakeet's voice activity check.
    package struct SpeechCheck: Sendable, Codable, Equatable {
        package var heard: Bool
        /// The highest chunk probability among the audio the check looked at.
        package var maxProbability: Float
        package var threshold: Float
    }

    /// One Whisper segment as the silent-span filter saw it.
    package struct Span: Sendable, Codable, Equatable {
        package var start: Double
        package var end: Double
        package var text: String
        package var silent: Bool
        /// Frame RMS, over the span and `SilentSpans.margin` on each side.
        package var loudestFrame: Float
        package var threshold: Float
        /// Loudest frame over the 10th percentile frame, as recorded and filtered. Nil when that percentile is zero.
        package var flatRatio: Float?
        package var filteredFlatRatio: Float?
        /// What WhisperKit's own no-speech and low-probability checks read.
        package var noSpeechProbability: Float
        package var averageLogProbability: Float
    }

    /// What the app's engine returns for the take.
    package var transcription: Transcription
    package var speechCheck: SpeechCheck?
    /// Whisper's text before the silent-span filter. Nil for other engines.
    package var decodedText: String?
    package var spans: [Span] = []
}

/// The frame levels the trimmer and the voiced count compare. For reporting: the verdicts come from those two.
package struct QuietLevels: Sendable, Codable, Equatable {
    /// RMS of the loudest whole 10 ms frame.
    package var loudestFrame: Float
    package var trimThreshold: Float
    package var voicedThresholdDb: Double

    package static func of(_ samples: [Float], features: AudioFeatures) -> QuietLevels {
        let loudest = SilentSpans.levels(of: samples, preEmphasis: 0).prefix(samples.count / SilenceTrimmer.frameLength).max() ?? 0
        let loudestDb = max(AudioFeatures.silenceDb, 20 * log10(max(Double(loudest), 1e-9)))
        return QuietLevels(
            loudestFrame: loudest,
            trimThreshold: max(SilenceTrimmer.minimumLevel, loudest * SilenceTrimmer.relativeLevel),
            voicedThresholdDb: max(
                AudioFeatures.absoluteThresholdDb,
                min(features.noiseFloorDb + AudioFeatures.marginDb, loudestDb - AudioFeatures.peakMarginDb)))
    }
}

package enum QuietProbe {
    /// Runs `engine` on an already trimmed take, in English with no saved words.
    package static func hear(_ samples: [Float], engine: any Transcriber) async throws -> QuietHearing {
        if let parakeet = engine as? ParakeetEngine { return try await parakeet.quietHearing(samples) }
        if let whisper = engine as? WhisperEngine { return try await whisper.quietHearing(samples) }
        return QuietHearing(transcription: try await engine.transcribe(samples: samples, language: .english))
    }

    /// The numbers `SilentSpans.silent` compares for each time range, with its own verdict for each.
    static func spanNumbers(_ times: [(start: Double, end: Double)], in audio: [Float]) -> [QuietHearing.Span] {
        let silent = SilentSpans.silent(times, in: audio)
        let levels = SilentSpans.levels(of: audio, preEmphasis: 0)
        let filtered = SilentSpans.levels(of: audio, preEmphasis: SilentSpans.preEmphasis)
        let threshold = min(SilenceTrimmer.minimumLevel, (levels.max() ?? 0) * SilenceTrimmer.relativeLevel)
        let rate = Double(SilenceTrimmer.sampleRate)
        let length = SilenceTrimmer.frameLength
        func sample(_ time: Double) -> Int { Int((min(max(time, 0), Double(audio.count) / rate) * rate).rounded()) }
        func ratio(_ values: ArraySlice<Float>) -> Float? {
            let sorted = values.sorted()
            guard let loudest = sorted.last, sorted[sorted.count / 10] > 0 else { return nil }
            return loudest / sorted[sorted.count / 10]
        }
        return zip(times, silent).map { time, silent in
            // A time that isn't finite has no frames, as in `silent`.
            let finite = time.start.isFinite && time.end.isFinite
            let lower = finite ? sample(time.start - SilentSpans.margin) : 0
            let upper = finite ? sample(time.end + SilentSpans.margin) : 0
            let range = lower < upper ? lower / length..<(upper + length - 1) / length : 0..<0
            return QuietHearing.Span(
                start: finite ? time.start : 0, end: finite ? time.end : 0, text: "", silent: silent,
                loudestFrame: levels[range].max() ?? 0, threshold: threshold, flatRatio: ratio(levels[range]),
                filteredFlatRatio: ratio(filtered[range]), noSpeechProbability: 0, averageLogProbability: 0)
        }
    }
}

extension ParakeetEngine {
    func quietHearing(_ samples: [Float]) async throws -> QuietHearing {
        guard let speechDetector else { throw EngineError.notPrepared(id: id) }
        let highest = OSAllocatedUnfairLock(initialState: Float(0))
        let heard = try await Self.hasSpeech(in: samples) { block in
            let results = try await speechDetector.process(block)
            highest.withLock { $0 = max($0, results.map(\.probability).max() ?? 0) }
            return results.contains(where: \.isVoiceActive)
        }
        let threshold = await speechDetector.config.defaultThreshold
        return QuietHearing(
            transcription: try await transcribe(samples: samples, language: .english),
            speechCheck: .init(heard: heard, maxProbability: highest.withLock { $0 }, threshold: threshold))
    }
}

extension WhisperEngine {
    /// `transcribe` with no saved words, keeping the segments the filter saw. One decode, so both texts are from the same pass.
    func quietHearing(_ samples: [Float]) async throws -> QuietHearing {
        guard let kit else { throw EngineError.notPrepared(id: id) }
        let request = DictationLanguageRequest.english
        let options = Self.decodingOptions(promptTokens: nil, language: Self.decodingLanguage(variant: variant, request: request))
        let clock = ContinuousClock()
        let start = clock.now
        let results = try await CandidateTextDecoder.$candidates.withValue(Self.detectionCandidates(variant: variant, request: request)) {
            try await kit.transcribe(audioArray: samples, decodeOptions: options)
        }
        let elapsed = (clock.now - start).seconds
        let special = kit.tokenizer?.specialTokens.specialTokenBegin ?? .max
        let decode: ([Int]) -> String = { kit.tokenizer?.decode(tokens: $0) ?? "" }
        let heard = Self.heard(results, samples: samples, firstSpecialToken: special, decode: decode)
        let segments = results.flatMap(\.segments)
        var spans = QuietProbe.spanNumbers(segments.map { (start: Double($0.start), end: Double($0.end)) }, in: samples)
        for (index, segment) in segments.enumerated() {
            spans[index].text = decode(segment.tokens.filter { $0 < special }).trimmingCharacters(in: .whitespacesAndNewlines)
            spans[index].noSpeechProbability = segment.noSpeechProb
            spans[index].averageLogProbability = segment.avgLogprob
        }
        return QuietHearing(
            transcription: Transcription(
                text: heard.text, words: heard.words, processingSeconds: elapsed, engineID: id,
                language: Self.transcriptionLanguage(variant: variant, request: request, detectedCode: results.first?.language)),
            decodedText: results.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines),
            spans: spans)
    }
}
