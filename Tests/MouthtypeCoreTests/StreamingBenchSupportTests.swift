import Testing
@testable import mouthtype_bench

@Suite struct StreamingBenchSupportTests {
    @Test func chunksCoverEverySampleOnce() {
        let ranges = StreamingBenchSupport.chunkRanges(sampleCount: 16_000, chunkMs: 160)
        #expect(ranges.count == 7)
        #expect(ranges.first == 0..<2_560)
        #expect(ranges.last == 15_360..<16_000)
        #expect(ranges.reduce(0) { $0 + $1.count } == 16_000)
    }

    @Test func emptyAudioHasNoChunks() {
        #expect(StreamingBenchSupport.chunkRanges(sampleCount: 0, chunkMs: 160).isEmpty)
    }

    @Test func deliveryTimeIsWhenTheChunkHasBeenSpoken() {
        #expect(StreamingBenchSupport.deliverySeconds(of: 0..<2_560) == 0.16)
        #expect(StreamingBenchSupport.deliverySeconds(of: 15_360..<16_000) == 1.0)
    }

    private func result(partial: Double?, final: Double, edits: Int, words: Int) -> StreamingClipResult {
        StreamingClipResult(
            name: "c", audioSeconds: 1, firstPartialSeconds: partial, finalAfterEndSeconds: final, edits: edits, referenceWords: words, hypothesis: "")
    }

    @Test func summaryUsesMediansAndPooledWER() {
        let summary = StreamingSummary.summarize([
            result(partial: 0.5, final: 0.1, edits: 1, words: 10),
            result(partial: 0.9, final: 0.3, edits: 0, words: 10),
            result(partial: nil, final: 0.2, edits: 2, words: 20),
        ])
        #expect(summary.clips == 3)
        #expect(summary.clipsWithPartial == 2)
        #expect(summary.medianFirstPartialSeconds == 0.7)
        #expect(summary.p95FirstPartialSeconds == 0.9)
        #expect(summary.medianFinalAfterEndSeconds == 0.2)
        #expect(summary.wer == 3.0 / 40.0)
    }

    @Test func summaryOfNothingIsZero() {
        let summary = StreamingSummary.summarize([])
        #expect(summary.medianFirstPartialSeconds == nil)
        #expect(summary.wer == 0)
    }

    @Test func tiersMapToEncoderContexts() {
        #expect(StreamingTier.latency2080.config.contextSuffix == "70_13_13")
        #expect(StreamingTier.latency1120.config.contextSuffix == "70_7_7")
        #expect(StreamingTier.latency560.config.contextSuffix == "70_2_5")
        #expect(StreamingTier.latency560.config.latencyMs == 560)
        #expect(StreamingTier(argument: "1120") == .latency1120)
        #expect(StreamingTier(argument: "700") == nil)
    }
}
