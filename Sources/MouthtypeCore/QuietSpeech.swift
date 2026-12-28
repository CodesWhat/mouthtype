import Foundation

/// Finds soft speech in a take the guard would drop: under `AudioFeatures`' floor, but over the level `SilenceTrimmer`
/// calls sound. Pure.
///
/// Only `AudioFeatures.compute` asks, and only when its own count is under `TranscriptGuard.minVoicedMs`. A frame has to
/// clear the trimmer's floor and rise above the take's own quiet level by `SilentSpans.flatRatio`, so steady noise doesn't
/// count, even beside a cough or the start cue. Frames count in runs of 50 ms or more, so clicks don't, and only where 50 ms
/// in a row of the audio around them rises above its own quiet level by `SilentSpans`' ratios, so hum doesn't, nor one spike
/// in it. A level can't tell the user's soft speech from a TV or another person about as loud, so those count too, which is
/// why a take let through here is marked `AudioFeatures.quiet` and never sends by itself. So is one whose own count passes
/// only on the hangover around short sounds, since clicks would otherwise let the soft audio behind them send.
enum QuietSpeech {
    /// The shortest run of frames that counts, 50 ms.
    static let minimumRun = 5

    /// The milliseconds of soft speech. `frameDb` and `floorDb` are `AudioFeatures`' frame levels and noise floor.
    static func voicedMs(samples: [Float], frameDb: [Double], floorDb: Double) -> Double {
        // A rise is judged over this many frames around a run; a shorter take has too little to judge.
        let window = SilentSpans.minimumFrames
        guard frameDb.count >= window,
            // The trimmer's own `Float` levels, so the two can't disagree about a level on its floor.
            let held = SilenceTrimmer.heldLevel(SilenceTrimmer.frameLevels(samples), minimum: SilenceTrimmer.minimumLevel)
        else { return 0 }
        let threshold = max(
            db(SilenceTrimmer.minimumLevel), floorDb + db(SilentSpans.flatRatio),
            min(floorDb + AudioFeatures.marginDb, db(held) - AudioFeatures.peakMarginDb))

        var runs: [Range<Int>] = []
        var start = 0
        while start < frameDb.count {
            guard frameDb[start] > threshold else {
                start += 1
                continue
            }
            var end = start + 1
            while end < frameDb.count, frameDb[end] > threshold { end += 1 }
            if end - start >= minimumRun { runs.append(start..<end) }
            start = end
        }
        // The rest can only take frames away, so a take whose runs are already too short needs no more work.
        guard milliseconds(runs.reduce(0) { $0 + $1.count }) >= TranscriptGuard.minVoicedMs else { return 0 }
        let levels = SilentSpans.levels(of: samples, preEmphasis: 0)
        let filtered = SilentSpans.levels(of: samples, preEmphasis: SilentSpans.preEmphasis)

        var counted = 0
        for run in runs {
            // A long run is judged a window at a time, so a slow change in steady noise can't add up to a rise.
            for lower in stride(from: run.lowerBound, to: run.upperBound, by: window) {
                let length = min(window, run.upperBound - lower)
                // A run that can hold a window keeps its last, short one inside, so the silence after it isn't a rise.
                let wanted = run.count >= window ? min(lower, run.upperBound - window) : lower - (window - length) / 2
                let first = min(max(wanted, 0), frameDb.count - window)
                let around = first..<(first + window)
                if rises(levels[around], filtered: filtered[around]) { counted += length }
            }
        }
        return milliseconds(counted)
    }

    /// Whether `minimumRun` frames in a row stand above the quiet level of these frames, the 10th percentile, each as recorded
    /// or with the low frequencies filtered out.
    private static func rises(_ levels: ArraySlice<Float>, filtered: ArraySlice<Float>) -> Bool {
        let quiet = levels.sorted()[levels.count / 10] * SilentSpans.flatRatio
        let filteredQuiet = filtered.sorted()[filtered.count / 10] * SilentSpans.filteredFlatRatio
        var run = 0
        for (level, sharp) in zip(levels, filtered) {
            run = level > quiet || sharp > filteredQuiet ? run + 1 : 0
            if run == minimumRun { return true }
        }
        return false
    }

    private static func milliseconds(_ frames: Int) -> Double {
        Double(frames * SilenceTrimmer.frameLength) * 1000 / Double(SilenceTrimmer.sampleRate)
    }

    private static func db(_ amplitude: Float) -> Double {
        20 * log10(Double(amplitude))
    }
}
