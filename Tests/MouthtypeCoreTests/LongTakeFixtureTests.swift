import Foundation
import Testing

@testable import mouthtype_bench

@Suite struct LongTakeFixtureTests {
    private static let rate = LongTakeBuilder.sampleRate

    /// Clips of 4 to 7 s: a tone at an amplitude well above the silence threshold, so the clips never look like room tone.
    private func sources(count: Int = 12) -> [LongTakeSource] {
        (0..<count).map { index in
            let seconds = 4 + Double(index % 4)
            let samples = (0..<Int(seconds * Double(Self.rate))).map { Float(0.2 * sin(Double($0) * 0.05 * Double(index + 1))) }
            return LongTakeSource(name: "real-clip-\(index)", samples: samples, reference: "clip \(index) words here")
        }
    }

    private func manifestURL() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/bakeoff-librispeech-manifest.json")
    }

    // MARK: Determinism

    @Test func sameSeedBuildsTheSameTake() {
        let a = LongTakeBuilder.build(kind: .plain, targetSeconds: 120, sources: sources(), seed: 7)
        let b = LongTakeBuilder.build(kind: .plain, targetSeconds: 120, sources: sources(), seed: 7)
        #expect(a.digest == b.digest)
        #expect(a.samples == b.samples)
        #expect(a.pauses == b.pauses)
        #expect(a.reference == b.reference)
    }

    @Test func differentSeedMovesThePauses() {
        let a = LongTakeBuilder.build(kind: .plain, targetSeconds: 120, sources: sources(), seed: 7)
        let b = LongTakeBuilder.build(kind: .plain, targetSeconds: 120, sources: sources(), seed: 8)
        #expect(a.digest != b.digest)
        #expect(a.pauses != b.pauses)
    }

    @Test func randomGeneratorIsStableAcrossBuilds() {
        var first = LongTakeRandom(seed: 1)
        var second = LongTakeRandom(seed: 1)
        #expect((0..<5).map { _ in first.next() } == (0..<5).map { _ in second.next() })
        var other = LongTakeRandom(seed: 2)
        var again = LongTakeRandom(seed: 1)
        #expect(again.next() != other.next())
    }

    @Test func takeLandsUnderTheTargetWithoutCuttingAClip() {
        let take = LongTakeBuilder.build(kind: .plain, targetSeconds: 120, sources: sources(), seed: 7)
        #expect(take.seconds <= 120)
        #expect(take.seconds > 120 - 7)
        let spoken = take.clipNames.count
        #expect(take.reference.components(separatedBy: " words here").count - 1 == spoken)
    }

    @Test func clipsCycleWhenTheCorpusRunsOut() {
        let take = LongTakeBuilder.build(kind: .plain, targetSeconds: 300, sources: sources(count: 3), seed: 7)
        #expect(take.clipNames.count > 3)
        #expect(take.clipNames.prefix(3) == ["real-clip-0", "real-clip-1", "real-clip-2"])
    }

    // MARK: Pauses

    @Test func pausesFollowTheSeededRanges() {
        let take = LongTakeBuilder.build(kind: .plain, targetSeconds: 600, sources: sources(), seed: 7)
        let gaps = take.pauses.filter { $0.kind == .gap }.map { Double($0.sampleCount) / Double(Self.rate) }
        let paragraphs = take.pauses.filter { $0.kind == .paragraph }.map { Double($0.sampleCount) / Double(Self.rate) }
        #expect(!gaps.isEmpty)
        #expect(gaps.allSatisfy { LongTakeBuilder.gapRange.contains($0 + 0.0001) || LongTakeBuilder.gapRange.contains($0 - 0.0001) })
        #expect(paragraphs.count >= 8)
        #expect(paragraphs.allSatisfy { LongTakeBuilder.paragraphRange.contains($0 + 0.0001) && $0 <= 2.5001 })
        #expect(paragraphs.contains { $0 > 1.28 })
    }

    @Test func paragraphPausesComeAboutEveryFortyFiveSeconds() {
        let take = LongTakeBuilder.build(kind: .plain, targetSeconds: 600, sources: sources(), seed: 7)
        let starts = take.pauses.filter { $0.kind == .paragraph }.map { Double($0.startSample) / Double(Self.rate) }
        #expect(starts.count >= 8)
        let spacing = zip(starts.dropFirst(), starts).map { $0 - $1 }
        #expect(spacing.allSatisfy { $0 >= LongTakeBuilder.paragraphEvery })
        #expect(spacing.allSatisfy { $0 < LongTakeBuilder.paragraphEvery + 12 })
    }

    @Test func pausesAreRoomToneBelowTheTrimmerThreshold() {
        let take = LongTakeBuilder.build(kind: .plain, targetSeconds: 120, sources: sources(), seed: 7)
        for pause in take.pauses where pause.kind == .gap || pause.kind == .paragraph {
            let slice = take.samples[pause.startSample..<(pause.startSample + pause.sampleCount)]
            #expect(slice.map { abs($0) }.max() ?? 0 <= LongTakeBuilder.roomTone)
        }
    }

    @Test func noPauseTakeHasNoPauseOverSixTenths() {
        let take = LongTakeBuilder.build(kind: .noPause, targetSeconds: 300, sources: sources(), seed: 7)
        #expect(take.pauses.allSatisfy { $0.kind == .gap })
        #expect(take.pauses.map(\.sampleCount).max().map { Double($0) / Double(Self.rate) } ?? 0 <= 0.6001)
    }

    @Test func noiseStretchesAreLoudEnoughToCountAsNotSilence() throws {
        let take = LongTakeBuilder.build(kind: .noiseStretches, targetSeconds: 600, sources: sources(), seed: 7)
        let stretches = take.pauses.filter { $0.kind == .noise }
        #expect(!stretches.isEmpty)
        for stretch in stretches {
            let seconds = Double(stretch.sampleCount) / Double(Self.rate)
            #expect((8...20).contains(seconds))
            let slice = take.samples[stretch.startSample..<(stretch.startSample + stretch.sampleCount)]
            let rms = (slice.reduce(0) { $0 + $1 * $1 } / Float(slice.count)).squareRoot()
            #expect(rms > 0.003)
        }
    }

    @Test func loudEventSitsLateAndRaisesThePeak() throws {
        let take = LongTakeBuilder.build(kind: .lateLoudEvent, targetSeconds: 300, sources: sources(), seed: 7)
        let events = take.pauses.filter { $0.kind == .loudEvent }
        #expect(events.count == 1)
        let event = try #require(events.first)
        #expect(Double(event.startSample) / Double(Self.rate) >= 300 * LongTakeBuilder.eventAt)
        let plain = LongTakeBuilder.build(kind: .plain, targetSeconds: 300, sources: sources(), seed: 7)
        #expect((take.samples.map { abs($0) }.max() ?? 0) > (plain.samples.map { abs($0) }.max() ?? 0) * 2)
    }

    // MARK: Manifest

    @Test func pinnedManifestVerifies() throws {
        let manifest = try LongTakeManifest.load(from: manifestURL())
        try manifest.verifyPinned()
        #expect(manifest.clips.count == LongTakeManifest.pinnedClipCount)
        #expect(manifest.revision == LongTakeManifest.pinnedRevision)
        #expect(manifest.idDigest == LongTakeManifest.pinnedIDDigest)
    }

    @Test func reorderedManifestFailsThePin() throws {
        var manifest = try LongTakeManifest.load(from: manifestURL())
        manifest = LongTakeManifest(dataset: manifest.dataset, revision: manifest.revision, clips: manifest.clips.reversed())
        #expect(throws: LongTakeManifest.Failure.self) { try manifest.verifyPinned() }
    }

    @Test func movedRevisionFailsThePin() throws {
        let real = try LongTakeManifest.load(from: manifestURL())
        let moved = LongTakeManifest(dataset: real.dataset, revision: "deadbeef", clips: real.clips)
        #expect(throws: LongTakeManifest.Failure.revisionMoved("deadbeef")) { try moved.verifyPinned() }
    }

    @Test func orderingFollowsTheManifestThenSortsTheRest() throws {
        let entries = ["b", "a", "c"].map { LongTakeManifest.Clip(id: $0, sha256: "0", text: "t") }
        let manifest = LongTakeManifest(dataset: "d", revision: "r", clips: entries)
        let names = ["synthetic-2", "real-a", "custom-1", "real-c", "real-b", "synthetic-1"]
        let ordered = try manifest.ordered(names, name: { $0 })
        #expect(ordered == ["real-b", "real-a", "real-c", "custom-1", "synthetic-1", "synthetic-2"])
    }

    @Test func aPinnedClipMissingFromTheCorpusIsAnError() {
        let manifest = LongTakeManifest(dataset: "d", revision: "r", clips: [.init(id: "x", sha256: "0", text: "t")])
        #expect(throws: LongTakeManifest.Failure.missingClip("real-x")) { try manifest.ordered(["real-y"], name: { $0 }) }
    }

    @Test func aPartialCorpusKeepsThePinnedOrderAndSkipsMissingClips() throws {
        let entries = ["b", "a", "c"].map { LongTakeManifest.Clip(id: $0, sha256: "0", text: "t") }
        let manifest = LongTakeManifest(dataset: "d", revision: "r", clips: entries)
        let ordered = try manifest.ordered(["custom-1", "real-c", "real-b"], name: { $0 }, allowMissing: true)
        #expect(ordered == ["real-b", "real-c", "custom-1"])
    }

    // MARK: Diff and feeder

    @Test func exactDiffSeesCaseAndPunctuationThatWERIgnores() {
        let result = ExactTextDiff.edits("so we went. Then left", "So we went, then left")
        #expect(result.count == 3)
        #expect(result.sample.first?.removed == "so")
        #expect(ExactTextDiff.edits("same words", "same words").count == 0)
    }

    @Test func exactDiffCountsInsertionsAndDeletions() {
        #expect(ExactTextDiff.edits("a b c", "a c").count == 1)
        #expect(ExactTextDiff.edits("a c", "a b c").count == 1)
        #expect(ExactTextDiff.edits("a b c d", "a x y d").count == 2)
    }

    @Test func unpacedFeederDeliversEverySampleInOrder() async throws {
        let samples = (0..<50_000).map { Float($0) }
        nonisolated(unsafe) var received: [Float] = []
        _ = try await LongTakeFeeder.feed(samples: samples, chunkMs: 160, paced: false) { received.append(contentsOf: $0) }
        #expect(received == samples)
    }

    @Test func pacedFeederHoldsChunksUntilTheyWouldHaveBeenSpoken() async throws {
        // 16,000 samples at 16 kHz is one second of audio in two 500 ms chunks. At 4x speed they are due 125 ms and
        // 250 ms after the start. Record what the feeder waits for and when it sinks, instead of timing a real sleep.
        let samples = [Float](repeating: 0.1, count: 16_000)
        nonisolated(unsafe) var events: [String] = []
        nonisolated(unsafe) var dues: [ContinuousClock.Instant] = []
        let began = ContinuousClock.now
        _ = try await LongTakeFeeder.feed(
            samples: samples, chunkMs: 500, paced: true, speed: 4,
            sleepUntil: { due in
                dues.append(due)
                events.append("wait")
            }
        ) { _ in events.append("sink") }
        #expect(events == ["wait", "sink", "wait", "sink"])
        try #require(dues.count == 2)
        // The feeder starts after `began`, so each due time can only be later than the offset it is scheduled at. A feeder
        // that scheduled each chunk at its first sample would put the first due at the start, not 125 ms in.
        #expect(dues[0] - began >= .milliseconds(125), "first chunk due \(dues[0] - began) after start")
        #expect(dues[1] - began >= .milliseconds(250), "second chunk due \(dues[1] - began) after start")
        let gap = dues[1] - dues[0]
        #expect(gap > .milliseconds(124) && gap < .milliseconds(126), "chunks due \(gap) apart")
    }
}
