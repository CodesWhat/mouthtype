import FluidAudio
import Foundation
import os
import Synchronization

/// Rescoring audio too long to hand over in one call. FluidAudio holds the CTC output for everything it is given, and
/// stitches its 15 s windows about 5 ms long each, so over one call the word times drift from that output (0.6 s at
/// 20 minutes, 3 s at 2 hours). Its scoring after the CTC pass also can't be cancelled. Each block starts on the same
/// window grid as the whole audio and restarts the drift.
extension VocabularyBooster {
    /// Audio past this is rescored in blocks: an imported file, or a dictation over 20 minutes.
    static let longAudioSeconds = 20.0 * 60
    /// Set while an imported file is transcribed. Nobody is waiting on a paste, so a long one gets the file budget.
    @TaskLocal static var rescoringFile = false
    /// A file's budget for each minute of audio. Rescoring 2 hours in blocks measured about 65 ms a minute on an M4 Pro,
    /// so this leaves over 4x headroom.
    static let defaultLongTimeoutPerMinute: Duration = .milliseconds(300)
    /// About how much speech a block holds. Cancelling waits for one at most, and the drift inside one stays under a CTC frame.
    static let blockSeconds = 120.0
    /// FluidAudio's CTC windows are `ASRConstants.maxModelSamples` long and overlap by 2 s.
    static let ctcStrideSamples = ASRConstants.maxModelSamples - 32_000
    /// Audio kept ahead of a block's first word: the rescorer's 0.5 s search margin, after the 2 s a window shares with
    /// the one before it.
    private static let leadSeconds = 2.5
    private static let trailSeconds = 0.5

    private static let blockLog = Logger(subsystem: "com.codeswhat.mouthtype", category: "vocabulary-boost")

    /// A stretch of the audio rescored on its own.
    struct Block: Equatable {
        var tokens: Range<Int>
        var samples: Range<Int>
    }

    /// Cuts the tokens into blocks of about `blockSeconds`, each between two sentences near that length, so no name is
    /// cut in two. The longest pause between words stands in where no sentence ends nearby.
    static func blocks(_ timings: [TokenTiming], sampleCount: Int) -> [Block] {
        guard let last = timings.last else { return [] }
        var cuts = [0]
        while let first = cuts.last, last.startTime - timings[first].startTime > blockSeconds * 1.25 {
            let from = timings[first].startTime
            var best: (index: Int, sentenceEnd: Bool, pause: Double)?
            // Where the last letter or number ended. A period's own time often runs up to the next word and hides the pause.
            var spoken = timings[first].endTime
            for index in (first + 1)..<timings.count {
                if timings[index - 1].token.contains(where: { $0.isLetter || $0.isNumber }) { spoken = timings[index - 1].endTime }
                let length = timings[index].startTime - from
                if length > blockSeconds * 1.25, best != nil { break }
                guard length >= blockSeconds * 0.75, WordAssembly.startsWord(timings[index].token) else { continue }
                let sentenceEnd = timings[index - 1].token.last.map { ".?!\u{2026}".contains($0) } ?? false
                let pause = timings[index].startTime - spoken
                if best.map({ (sentenceEnd ? 1 : 0, pause) > ($0.sentenceEnd ? 1 : 0, $0.pause) }) ?? true {
                    best = (index, sentenceEnd, pause)
                }
            }
            guard let best else { break }
            cuts.append(best.index)
        }
        cuts.append(timings.count)
        return zip(cuts, cuts.dropFirst()).map { lower, upper in
            Block(
                tokens: lower..<upper,
                samples: window(from: timings[lower].startTime, to: timings[upper - 1].endTime, sampleCount: sampleCount))
        }
    }

    /// The whole CTC windows that hold `start` to `end` with its margins, so their output matches the whole audio's.
    private static func window(from start: Double, to end: Double, sampleCount: Int) -> Range<Int> {
        let rate = Double(SilenceTrimmer.sampleRate)
        let first = Int(max(0, start - leadSeconds) * rate) / ctcStrideSamples
        let lastWindow = Int(((end + trailSeconds) * rate / Double(ctcStrideSamples)).rounded(.up)) - 1
        let upper = max(first, lastWindow) * ctcStrideSamples + ASRConstants.maxModelSamples
        return min(first * ctcStrideSamples, sampleCount)..<min(upper, sampleCount)
    }

    /// The words the tokens spell, split the way the transcript is.
    private static func spelled(_ timings: ArraySlice<TokenTiming>) -> [Substring] {
        timings.map(\.token).joined().replacingOccurrences(of: "\u{2581}", with: " ").split(whereSeparator: \.isWhitespace)
    }

    /// The blocks rescored so far, so a passed limit can keep them.
    final class BlockProgress: Sendable {
        private struct State {
            var plain: [BoostedText.Block] = []
            var done: [BoostedText.Block] = []
            var applied: [String] = []
            var changed = false
        }

        private let state = Mutex(State())

        func plan(_ plain: [BoostedText.Block]) { state.withLock { $0.plain = plain } }

        func record(_ block: BoostedText.Block, applied: [String], changed: Bool) {
            state.withLock {
                $0.done.append(block)
                $0.applied = applied
                $0.changed = changed
            }
        }

        /// The finished blocks followed by the rest as the engine read them. `boosted` is nil when nothing finished
        /// changed, which leaves the plain transcript.
        func partial() -> (boosted: BoostedText?, done: Int, total: Int) {
            state.withLock { state in
                let blocks = state.done + state.plain.dropFirst(state.done.count)
                let boosted =
                    state.changed
                    ? BoostedText(text: blocks.map(\.text).joined(separator: " "), appliedTerms: state.applied, blocks: blocks) : nil
                return (boosted, state.done.count, state.plain.count)
            }
        }
    }

    /// Rescores block by block, each against its own audio and word times. Nil when nothing changed, when the task was
    /// cancelled, or when the tokens don't spell the transcript and so can't be cut with it.
    static func rescoreInBlocks(
        _ session: any VocabularyRescoring, bias: VocabularyBias?, text: String, tokenTimings: [TokenTiming], samples: [Float],
        progress: BlockProgress? = nil
    ) async -> BoostedText? {
        let blocks = blocks(tokenTimings, sampleCount: samples.count)
        let originals = blocks.map { spelled(tokenTimings[$0.tokens]) }
        guard originals.flatMap({ $0 }) == text.split(whereSeparator: \.isWhitespace) else {
            blockLog.warning("the word times don't match the transcript; using the plain transcript")
            return nil
        }
        progress?.plan(zip(blocks, originals).map { BoostedText.Block(tokens: $0.tokens, text: $1.joined(separator: " ")) })
        var rescored: [BoostedText.Block] = []
        var applied: [String] = []
        var seen = Set<String>()
        var changed = false
        for (block, words) in zip(blocks, originals) {
            guard !Task.isCancelled else { return nil }
            let original = words.joined(separator: " ")
            let offset = Double(block.samples.lowerBound) / Double(SilenceTrimmer.sampleRate)
            let local = tokenTimings[block.tokens].map {
                TokenTiming(
                    token: $0.token, tokenId: $0.tokenId, startTime: $0.startTime - offset, endTime: $0.endTime - offset,
                    confidence: $0.confidence)
            }
            let rescore = await session.rescore(text: original, tokenTimings: local, samples: Array(samples[block.samples]))
            let boosted = rescore.flatMap { Self.boosted($0, over: original, bias: bias) }
            if let boosted {
                changed = true
                applied += boosted.appliedTerms.filter { seen.insert($0.lowercased()).inserted }
            }
            rescored.append(BoostedText.Block(tokens: block.tokens, text: boosted?.text ?? original))
            progress?.record(rescored[rescored.count - 1], applied: applied, changed: changed)
        }
        guard changed, !Task.isCancelled else { return nil }
        return BoostedText(text: rescored.map(\.text).joined(separator: " "), appliedTerms: applied, blocks: rescored)
    }

    /// The units' words re-timed to the boosted text, a block at a time when it was rescored in blocks, so a long file
    /// is never aligned whole.
    static func retimed(_ units: [SubwordUnit], to boosted: BoostedText) -> [WordTiming] {
        guard !boosted.blocks.isEmpty else { return realign(WordAssembly.assemble(units), to: boosted.text) }
        return boosted.blocks.flatMap { realign(WordAssembly.assemble(Array(units[$0.tokens])), to: $0.text) }
    }
}
