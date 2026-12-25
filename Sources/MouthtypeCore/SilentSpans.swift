import Foundation

/// Finds the spans of a 16 kHz capture that hold no sound, so an engine's lines for quiet stretches can be left out. Pure.
///
/// Much narrower than `SilenceTrimmer`, because a span it names loses its words: the threshold is the lower of the
/// trimmer's two levels, so a loud noise elsewhere can't make a quiet speaker count as silence.
enum SilentSpans {
    /// Audio looked at on each side of a span, because an engine's times are not exact.
    static let margin = 0.5

    /// One flag per span, in seconds from the first sample, true when no 10 ms frame within `margin` of it is above the
    /// threshold. A span with invalid or empty times is never flagged.
    static func silent(_ spans: [(start: Double, end: Double)], in audio: [Float]) -> [Bool] {
        let length = SilenceTrimmer.frameLength
        var levels = [Float](repeating: 0, count: (audio.count + length - 1) / length)
        audio.withUnsafeBufferPointer { samples in
            for f in levels.indices {
                let frame = samples[(f * length)..<min((f + 1) * length, samples.count)]
                var sum: Float = 0
                for s in frame { sum += s * s }
                levels[f] = (sum / Float(frame.count)).squareRoot()
            }
        }
        let peak = levels.max() ?? 0
        let threshold = min(SilenceTrimmer.minimumLevel, peak * SilenceTrimmer.relativeLevel)
        let rate = Double(SilenceTrimmer.sampleRate)
        return spans.map { span in
            guard span.start.isFinite, span.end.isFinite, span.end > span.start else { return false }
            // Clamped as seconds, so a time far outside the audio can't overflow the conversion to a sample index.
            let duration = Double(audio.count) / rate
            let from = Int(min(max(span.start - margin, 0), duration) * rate)
            let to = Int(min(max(span.end + margin, 0), duration) * rate)
            guard from < to else { return true }
            return !levels[(from / length)..<((to + length - 1) / length)].contains { $0 > threshold }
        }
    }
}
