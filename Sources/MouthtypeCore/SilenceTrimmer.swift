// Adapted from Parrot (https://github.com/humanitas-labs/parrot, 0eb4708), MIT License, Copyright (c) 2026 Humanitas Labs.
import Foundation

/// Cuts leading and trailing silence from a 16 kHz capture with a simple
/// energy threshold. Pure.
///
/// It errs toward keeping audio: a margin stays on each side, and a capture
/// whose loudest frame never clears the threshold comes back unchanged.
public enum SilenceTrimmer {
    public struct Result: Equatable, Sendable {
        public var samples: [Float]
        /// Milliseconds cut from the head. Word timings from the engine are relative to the trimmed audio; add this back.
        public var headTrimmedMs: Double
        public var tailTrimmedMs: Double
    }

    public static let sampleRate = 16_000
    /// 10 ms frames.
    public static let frameLength = 160
    /// Frames quieter than this RMS are silence whatever the rest of the capture.
    public static let minimumLevel: Float = 0.003
    /// Frames quieter than this fraction of the loudest held level (-26 dB) are silence.
    public static let relativeLevel: Float = 0.05
    /// The loudest level held for this many frames (150 ms) sets the relative thresholds, so a click or a knock doesn't.
    static let heldFrames = 15
    /// Where nothing is held that long, the loudest held this long (50 ms) does.
    static let shortHeldFrames = 5
    /// Audio kept before the first voiced frame, for soft onsets.
    public static let leadMargin = 0.25
    /// Audio kept after the last voiced frame, for trailing consonants.
    public static let trailMargin = 0.35

    public static func trim(_ audio: [Float]) -> Result {
        trim(audio, to: voicedRange(audio))
    }

    /// `trim` with the range already computed by `voicedRange(audio)`, so a caller that needed it first scans once.
    public static func trim(_ audio: [Float], to voiced: Range<Int>?) -> Result {
        guard let range = voiced, range.count != audio.count else {
            return Result(samples: audio, headTrimmedMs: 0, tailTrimmedMs: 0)
        }
        return Result(
            samples: Array(audio[range]),
            headTrimmedMs: Double(range.lowerBound) * 1000 / Double(sampleRate),
            tailTrimmedMs: Double(audio.count - range.upperBound) * 1000 / Double(sampleRate)
        )
    }

    /// The sample range to keep, or nil if nothing clears the threshold.
    public static func voicedRange(_ audio: [Float]) -> Range<Int>? {
        let levels = frameLevels(audio)
        guard !levels.isEmpty else { return nil }
        let peak = levels.max() ?? 0
        let threshold = Self.threshold(levels)
        guard peak >= threshold,
            let first = levels.firstIndex(where: { $0 >= threshold }),
            let last = levels.lastIndex(where: { $0 >= threshold })
        else { return nil }
        func range(from first: Int, through last: Int) -> Range<Int> {
            let start = max(0, first * frameLength - Int(leadMargin * Double(sampleRate)))
            let end = min(audio.count, (last + 1) * frameLength + Int(trailMargin * Double(sampleRate)))
            return start..<end
        }
        let kept = range(from: first, through: last)
        guard threshold > minimumLevel,
            let softFirst = levels.firstIndex(where: { $0 >= minimumLevel }),
            let softLast = levels.lastIndex(where: { $0 >= minimumLevel })
        else { return kept }
        let wider = range(from: softFirst, through: softLast)
        let extraMs = Double(wider.count - kept.count) * 1000 / Double(sampleRate)
        guard extraMs >= TranscriptGuard.minVoicedMs else { return kept }

        // A short loud sound can set the relative cutoff above the speech the quiet guard would keep.
        let frameDb = levels.map { AudioFeatures.db(Double($0)) }
        let floorDb = frameDb.sorted()[frameDb.count / 10]
        let soft = QuietSpeech.voicedMs(samples: audio, frameDb: frameDb, floorDb: floorDb)
        return soft >= TranscriptGuard.minVoicedMs ? wider : kept
    }

    /// The RMS of each whole frame.
    static func frameLevels(_ audio: [Float]) -> [Float] {
        let frames = audio.count / frameLength
        var levels = [Float](repeating: 0, count: frames)
        audio.withUnsafeBufferPointer { samples in
            for f in 0..<frames {
                var sum: Float = 0
                for s in samples[(f * frameLength)..<((f + 1) * frameLength)] { sum += s * s }
                levels[f] = (sum / Float(frameLength)).squareRoot()
            }
        }
        return levels
    }

    /// The frame level a take has to reach to count as sound.
    static func threshold(_ levels: [Float]) -> Float {
        max(minimumLevel, (heldLevel(levels, minimum: minimumLevel) ?? 0) * relativeLevel)
    }

    /// The loudest level held for 150 ms at `minimum` or over, else for 50 ms, else the loudest frame. Nil without frames.
    /// Each is at most the peak, so a range cut by it never leaves out what the loudest frame's would keep.
    static func heldLevel<Level: Comparable>(_ levels: [Level], minimum: Level) -> Level? {
        for frames in [heldFrames, shortHeldFrames] where levels.count >= frames {
            let held = (0...(levels.count - frames)).lazy.compactMap { levels[$0..<($0 + frames)].min() }.max()
            if let held, held >= minimum { return held }
        }
        return levels.max()
    }
}
