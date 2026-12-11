import Foundation
import Synchronization
import Testing
@testable import MouthtypeCore

@Suite(.timeLimit(.minutes(1))) struct StatsObservationTests {
    private final class Counter: Sendable {
        private let value = Mutex(0)
        var count: Int { value.withLock { $0 } }
        func bump() { value.withLock { $0 += 1 } }
    }

    private final class Latest: Sendable {
        private let snapshot = Mutex<StatsSnapshot?>(nil)
        var current: StatsSnapshot? { snapshot.withLock { $0 } }
        func set(_ new: StatsSnapshot) { snapshot.withLock { $0 = new } }
    }

    private let zone = TimeZone(secondsFromGMT: 0)!
    private let now = Date(timeIntervalSince1970: 1_792_000_000)

    private func makeStore() throws -> (TranscriptStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-stats-obs-\(UUID().uuidString)")
        return (try TranscriptStore(url: dir.appendingPathComponent("mouthtype.sqlite")), dir)
    }

    private func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        if !condition() { Issue.record("waitUntil: condition never held within 10s", sourceLocation: sourceLocation) }
    }

    private func observe(_ store: TranscriptStore, recomputed: Counter, latest: Latest) -> TakesObservation {
        let (zone, now) = (zone, now)
        return store.observeStats(
            typingWPM: StatsEngine.defaultTypingWPM, timeZone: zone, now: { now }, lifetimeRecomputed: { recomputed.bump() },
            onError: { Issue.record("observation failed: \($0)") }, onChange: { latest.set($0) })
    }

    @Test func aStagedTakeRecomputesTheLifetimeAggregatesOnlyAtInsertion() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let recomputed = Counter()
        let latest = Latest()
        let observation = observe(store, recomputed: recomputed, latest: latest)
        defer { observation.cancel() }
        await waitUntil { latest.current != nil }
        #expect(recomputed.count == 1)

        let id = try store.begin(DictationStart(startedAt: now))
        try store.recordLock(id, mode: .handsFree, trigger: .doubleTap)
        try store.recordCapture(id, CaptureRecord(audioMs: 30_000, voicedMs: 30_000))
        try store.recordTranscription(
            id,
            TranscriptionRecord(
                transcription: Transcription(text: "one two three", words: [], processingSeconds: 0.1, engineID: "t"),
                rawText: "one two three"))
        try store.recordInsertion(id, InsertionRecord(finalText: "one two three"))
        await waitUntil { latest.current?.report.wordsAllTime == 3 }
        #expect(recomputed.count == 2)
    }

    @Test func deletingATakeStillRefreshesTheLifetimeNumbers() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try store.begin(DictationStart(startedAt: now))
        try store.recordInsertion(id, InsertionRecord(finalText: "one two three"))
        let recomputed = Counter()
        let latest = Latest()
        let observation = observe(store, recomputed: recomputed, latest: latest)
        defer { observation.cancel() }
        await waitUntil { latest.current?.report.wordsAllTime == 3 }
        try store.delete(id)
        await waitUntil { latest.current?.report.wordsAllTime == 0 }
        #expect(recomputed.count == 2)
    }
}
