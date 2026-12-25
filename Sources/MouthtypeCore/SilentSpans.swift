import Foundation

/// Finds the spans of a 16 kHz capture that hold no sound, so an engine's lines for quiet stretches can be left out. Pure.
///
/// A span is silent only when it is both quiet and flat. Quiet means no frame is above the threshold, which is the lower of
/// `SilenceTrimmer`'s two levels, so a loud noise elsewhere can't raise it. Level alone isn't enough: real speech can be
/// recorded under `SilenceTrimmer.minimumLevel`, and next to a louder speaker it looks like silence. Flat means the level
/// barely changes. Speech rises and falls, hiss and room tone don't.
///
/// A span that starts at least `margin` past the last sample is silent without either test: nothing can have been said there.
enum SilentSpans {
    /// Audio looked at on each side of a span, because an engine's times are not exact.
    static let margin = 0.5
    /// A span is flat when its loudest frame is under this many times the level of its 10th percentile frame. Steady noise
    /// measured about 1.3 times, the quietest real speech about 25 times.
    static let flatRatio: Float = 4
    /// With fewer frames than this there is too little to call a span flat, so it is kept.
    static let minimumFrames = 20

    /// One flag per span, in seconds from the first sample, true when the 10 ms frames within `margin` of it are quiet and
    /// flat, or when it starts at least `margin` past the end. A span with invalid or empty times, or any span of empty audio,
    /// is never flagged. Short of that far past the end, neither is a span with too few frames.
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
            if !audio.isEmpty, span.start >= duration + margin { return true }
            let from = Int(min(max(span.start - margin, 0), duration) * rate)
            let to = Int(min(max(span.end + margin, 0), duration) * rate)
            let frames = levels[(from / length)..<((to + length - 1) / length)]
            guard frames.count >= minimumFrames, !frames.contains(where: { $0 > threshold }) else { return false }
            let sorted = frames.sorted()
            let loudest = sorted[sorted.count - 1]
            return loudest == 0 || loudest < flatRatio * sorted[sorted.count / 10]
        }
    }
}
