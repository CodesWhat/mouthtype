import Foundation

/// Finds the spans of a 16 kHz capture that hold no sound, so an engine's lines for quiet stretches can be left out. Pure.
///
/// A span is silent only when it is both quiet and flat. Quiet means no frame is above the threshold, which is the lower of
/// `SilenceTrimmer`'s two levels, so a loud noise elsewhere can't raise it. Level alone isn't enough: real speech can be
/// recorded under `SilenceTrimmer.minimumLevel`, and next to a louder speaker it looks like silence. Flat means the level
/// barely changes, both as recorded and with the low frequencies filtered out. Speech rises and falls, hiss and room tone
/// don't, and the filter keeps a hum or a DC offset under quiet speech from hiding the rise and fall.
///
/// A span that starts at least `margin` past the last sample needs neither test: nothing can have been said there.
///
/// An engine's times can be off by a second or more, so even then a span is kept when there is sound above the threshold within
/// `timingError` of it that no neighbor claims: none before `margin` after the span before it in time, and none after `margin`
/// before the one after it.
enum SilentSpans {
    /// Audio looked at on each side of a span, because an engine's times are not exact.
    static let margin = 0.5
    /// How far a span's times can be off. Unclaimed sound farther away isn't the span's: Whisper often ends a line early, and
    /// that tail would keep a line it made up half a minute later.
    static let timingError = 3.0
    /// A span is flat when its loudest frame is under this many times the level of its 10th percentile frame. Measured:
    /// steady noise about 1.2 times, up to about 1.3 over a long span, and real speech 6 dB over hiss from 1.6 times. Uneven
    /// noise goes over it and keeps an invented line, which is accepted rather than losing speech.
    static let flatRatio: Float = 1.4
    /// The limit after the filter. Both have to hold: alone, the filtered one drops speech over white noise.
    static let filteredFlatRatio: Float = 2
    /// Each sample has this much of the one before it taken away, which removes a DC offset and most of a hum.
    static let preEmphasis: Float = 0.97
    /// With fewer frames than this there is too little to call a span flat, so it is kept.
    static let minimumFrames = 20

    /// One flag per span, in seconds from the first sample, true when the span is silent. A span with invalid or empty times,
    /// or any span of empty audio, is never flagged and, if its times are invalid, is nobody's neighbor.
    static func silent(_ spans: [(start: Double, end: Double)], in audio: [Float]) -> [Bool] {
        let length = SilenceTrimmer.frameLength
        let levels = levels(of: audio, frames: 0..<(audio.count + length - 1) / length, preEmphasis: 0)
        let peak = levels.max() ?? 0
        let threshold = min(SilenceTrimmer.minimumLevel, peak * SilenceTrimmer.relativeLevel)
        let rate = Double(SilenceTrimmer.sampleRate)
        let duration = Double(audio.count) / rate
        // Clamped as seconds, so a time far outside the audio can't overflow the conversion to a sample index.
        func frames(from: Double, to: Double) -> Range<Int> {
            let lower = min(max(from, 0), duration)
            let upper = min(max(to, 0), duration)
            guard lower < upper else { return 0..<0 }
            return Int(lower * rate) / length..<(Int(upper * rate) + length - 1) / length
        }
        /// The span's own test, before its neighbors are looked at.
        func seemsSilent(_ span: (start: Double, end: Double)) -> Bool {
            if !audio.isEmpty, span.start >= duration + margin { return true }
            let range = frames(from: span.start - margin, to: span.end + margin)
            guard range.count >= minimumFrames, !levels[range].contains(where: { $0 > threshold }) else { return false }
            // The filtered levels are computed only here, for the few spans that get this far.
            return levels[range].allSatisfy { $0 == 0 }
                || isFlat(levels[range], under: flatRatio)
                    && isFlat(Self.levels(of: audio, frames: range, preEmphasis: preEmphasis)[...], under: filteredFlatRatio)
        }
        let order = spans.indices
            .filter { spans[$0].start.isFinite && spans[$0].end.isFinite && spans[$0].end > spans[$0].start }
            .sorted { (spans[$0].start, spans[$0].end) < (spans[$1].start, spans[$1].end) }
        var silent = [Bool](repeating: false, count: spans.count)
        for (position, index) in order.enumerated() where seemsSilent(spans[index]) {
            let claimedBefore = position > 0 ? spans[order[position - 1]].end + margin : 0
            let claimedAfter = position + 1 < order.count ? spans[order[position + 1]].start - margin : duration
            let from = max(claimedBefore, spans[index].start - timingError)
            let to = min(claimedAfter, spans[index].end + timingError)
            silent[index] = !levels[frames(from: from, to: to)].contains { $0 > threshold }
        }
        return silent
    }

    private static func isFlat(_ levels: ArraySlice<Float>, under ratio: Float) -> Bool {
        let sorted = levels.sorted()
        return sorted[sorted.count - 1] < ratio * sorted[sorted.count / 10]
    }

    /// The RMS of each frame in `frames`, of `x[i] - preEmphasis * x[i - 1]`. The first sample counts as its own predecessor.
    private static func levels(of audio: [Float], frames: Range<Int>, preEmphasis: Float) -> [Float] {
        let length = SilenceTrimmer.frameLength
        return audio.withUnsafeBufferPointer { samples in
            frames.map { f in
                let start = f * length
                let end = min(start + length, samples.count)
                var previous = samples[max(start - 1, 0)]
                var sum: Float = 0
                for i in start..<end {
                    let value = samples[i] - preEmphasis * previous
                    previous = samples[i]
                    sum += value * value
                }
                return (sum / Float(end - start)).squareRoot()
            }
        }
    }
}
