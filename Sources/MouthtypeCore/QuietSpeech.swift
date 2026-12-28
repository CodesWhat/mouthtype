import Foundation

/// Finds soft speech in a take the guard would drop: under `AudioFeatures`' floor, but over the level `SilenceTrimmer`
/// calls sound. Pure.
///
/// Only `AudioFeatures.compute` asks, and only when its own count is under `TranscriptGuard.minVoicedMs`. A frame has to
/// clear the trimmer's floor and rise above the take's own quiet level by `SilentSpans.flatRatio`, so steady noise doesn't
/// count, even beside a cough or the start cue. Frames count in runs of 50 ms or more, so clicks don't, and only where the
/// audio around them isn't flat by `SilentSpans`' test. A level can't tell the user's soft speech from a TV or another
/// person about as loud, so those count too.
enum QuietSpeech {
    /// The shortest run of frames that counts, 50 ms.
    static let minimumRun = 5

    /// The milliseconds of soft speech. `frameDb` and `floorDb` are `AudioFeatures`' frame levels and noise floor.
    static func voicedMs(samples: [Float], frameDb: [Double], floorDb: Double) -> Double {
        // The flat test needs this many frames around a run; a shorter take has too little to judge.
        let window = SilentSpans.minimumFrames
        guard frameDb.count >= window, let loudestDb = frameDb.max() else { return 0 }
        let threshold = max(
            db(SilenceTrimmer.minimumLevel), floorDb + db(SilentSpans.flatRatio),
            min(floorDb + AudioFeatures.marginDb, loudestDb - AudioFeatures.peakMarginDb))
        guard loudestDb > threshold else { return 0 }
        let levels = SilentSpans.levels(of: samples, preEmphasis: 0)
        let filtered = SilentSpans.levels(of: samples, preEmphasis: SilentSpans.preEmphasis)

        var counted = 0
        var start = 0
        while start < frameDb.count {
            guard frameDb[start] > threshold else {
                start += 1
                continue
            }
            var end = start + 1
            while end < frameDb.count, frameDb[end] > threshold { end += 1 }
            if end - start >= minimumRun {
                // A long run is judged a window at a time, so a slow change in steady noise can't add up to a rise.
                for lower in stride(from: start, to: end, by: window) {
                    let length = min(window, end - lower)
                    let first = min(max(lower - (window - length) / 2, 0), frameDb.count - window)
                    let around = first..<(first + window)
                    if !SilentSpans.isFlat(levels[around], filtered: filtered[around]) { counted += length }
                }
            }
            start = end
        }
        return Double(counted * SilenceTrimmer.frameLength) * 1000 / Double(SilenceTrimmer.sampleRate)
    }

    private static func db(_ amplitude: Float) -> Double {
        20 * log10(Double(amplitude))
    }
}
