import Foundation

/// Finds the spans of a 16 kHz capture that hold no sound, so an engine's lines for quiet stretches can be left out. Pure.
///
/// A span is silent only when it is both quiet and flat. Quiet means no frame is above the threshold, which is the lower of
/// `SilenceTrimmer`'s two levels, so a loud noise elsewhere can't raise it. Level alone isn't enough: real speech can be
/// recorded under `SilenceTrimmer.minimumLevel`, and next to a louder speaker it looks like silence. Flat means the level
/// barely changes, both as recorded and with the low frequencies filtered out. Speech rises and falls, hiss and room tone
/// don't, and the filter keeps a hum or a DC offset under quiet speech from hiding the rise and fall.
///
/// A span that starts at least `margin` past the last sample needs neither test: nothing was said where it is timed.
///
/// An engine's times can be off by a second or more, so even then a span is kept when unclaimed audio within `timingError` of
/// it holds sound: a frame above the threshold, or a level that isn't flat. Only spans that hold sound themselves claim
/// audio, `margin` to each side, so one invented line can't claim another line's word. A word timed more than `timingError`
/// from its sound is lost.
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
    /// The limit after the filter. Both have to hold: alone, the filtered one drops speech over white noise. Not 1.4, which
    /// kept 15 of 120 noise-only spans.
    static let filteredFlatRatio: Float = 1.5
    /// Each sample has this much of the one before it taken away, which removes a DC offset and most of a hum.
    static let preEmphasis: Float = 0.97
    /// With fewer frames than this there is too little to call audio flat or not.
    static let minimumFrames = 20

    /// One flag per span, in seconds from the first sample, true when the span is silent. A span with invalid or empty times
    /// is never flagged and claims nothing. No span of empty audio is flagged.
    static func silent(_ spans: [(start: Double, end: Double)], in audio: [Float]) -> [Bool] {
        let length = SilenceTrimmer.frameLength
        let levels = levels(of: audio, preEmphasis: 0)
        let filtered = Self.levels(of: audio, preEmphasis: preEmphasis)
        let peak = levels.max() ?? 0
        let threshold = min(SilenceTrimmer.minimumLevel, peak * SilenceTrimmer.relativeLevel)
        let rate = Double(SilenceTrimmer.sampleRate)
        let duration = Double(audio.count) / rate
        // Clamped as seconds, so a time far outside the audio can't overflow the conversion to a sample index.
        func sample(_ time: Double) -> Int { Int((min(max(time, 0), duration) * rate).rounded()) }
        /// Every frame that touches the time range.
        func frames(from: Double, to: Double) -> Range<Int> {
            let lower = sample(from)
            let upper = sample(to)
            guard lower < upper else { return 0..<0 }
            return lower / length..<(upper + length - 1) / length
        }
        func isLoud(_ range: Range<Int>) -> Bool { levels[range].contains { $0 > threshold } }
        func isFlat(_ range: Range<Int>) -> Bool { Self.isFlat(levels[range], filtered: filtered[range]) }
        /// The span's own test, before the audio around it is looked at.
        func seemsSilent(_ span: (start: Double, end: Double)) -> Bool {
            if !audio.isEmpty, span.start >= duration + margin { return true }
            let range = frames(from: span.start - margin, to: span.end + margin)
            return range.count >= minimumFrames && !isLoud(range) && isFlat(range)
        }

        var silent = [Bool](repeating: false, count: spans.count)
        var claims: [Range<Int>] = []
        for (index, span) in spans.enumerated() where span.start.isFinite && span.end.isFinite && span.end > span.start {
            if seemsSilent(span) {
                silent[index] = true
                continue
            }
            // Only frames wholly inside are claimed, except that the last, partial frame goes with the end of the audio.
            let lower = (sample(span.start - margin) + length - 1) / length
            let upper = sample(span.end + margin)
            let end = upper == audio.count ? levels.count : upper / length
            if lower < end { claims.append(lower..<end) }
        }
        // Merged into ranges that don't touch, in order, so each span finds the ones near it by binary search.
        var claimed: [Range<Int>] = []
        for claim in claims.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = claimed.last, claim.lowerBound <= last.upperBound {
                claimed[claimed.count - 1] = last.lowerBound..<max(last.upperBound, claim.upperBound)
            } else {
                claimed.append(claim)
            }
        }
        /// Whether some unclaimed piece of `window` holds sound. Each piece is tested alone, so a join between two noise
        /// levels can't look like speech.
        func hasUnclaimedSound(in window: Range<Int>) -> Bool {
            func holdsSound(_ piece: Range<Int>) -> Bool { isLoud(piece) || piece.count >= minimumFrames && !isFlat(piece) }
            var low = 0
            var high = claimed.count
            while low < high {
                let middle = (low + high) / 2
                if claimed[middle].upperBound <= window.lowerBound { low = middle + 1 } else { high = middle }
            }
            var next = window.lowerBound
            for claim in claimed[low...] {
                if claim.lowerBound >= window.upperBound { break }
                if next < claim.lowerBound, holdsSound(next..<claim.lowerBound) { return true }
                next = claim.upperBound
            }
            return next < window.upperBound && holdsSound(next..<window.upperBound)
        }
        for index in spans.indices where silent[index] {
            silent[index] = !hasUnclaimedSound(in: frames(from: spans[index].start - timingError, to: spans[index].end + timingError))
        }
        return silent
    }

    /// Whether these frames are flat, both as recorded and with the low frequencies filtered out, or are digital silence.
    static func isFlat(_ levels: ArraySlice<Float>, filtered: ArraySlice<Float>) -> Bool {
        levels.allSatisfy { $0 == 0 } || isFlat(levels, under: flatRatio) && isFlat(filtered, under: filteredFlatRatio)
    }

    private static func isFlat(_ levels: ArraySlice<Float>, under ratio: Float) -> Bool {
        let sorted = levels.sorted()
        return sorted[sorted.count - 1] < ratio * sorted[sorted.count / 10]
    }

    /// The RMS of each frame of `x[i] - preEmphasis * x[i - 1]`. The first sample counts as its own predecessor.
    static func levels(of audio: [Float], preEmphasis: Float) -> [Float] {
        let length = SilenceTrimmer.frameLength
        return audio.withUnsafeBufferPointer { samples in
            (0..<(samples.count + length - 1) / length).map { f in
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
