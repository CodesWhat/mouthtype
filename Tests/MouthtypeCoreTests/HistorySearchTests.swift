import Foundation
import MouthtypeTestSupport
import Synchronization
import Testing

@testable import MouthtypeCore

struct HistorySearchTests {
    private final class Seen: Sendable {
        private let storage = Mutex<[HistoryMatches]>([])
        var all: [HistoryMatches] { storage.withLock { $0 } }
        func add(_ matches: HistoryMatches) { storage.withLock { $0.append(matches) } }
    }

    private static let zone = TimeZone(identifier: "America/New_York")!
    /// Noon on 9 December 2026 in New York.
    private static let base = Date(timeIntervalSince1970: 1_796_835_600)
    private static let week = HistoryDays(first: "2026-12-06", last: "2026-12-12")

    private let store: TranscriptStore

    init() throws {
        store = try TranscriptStore(url: TestScratch.folder("history-search").appendingPathComponent("history.sqlite"))
    }

    @discardableResult
    private func take(
        _ text: String?, days: Double = 0, minutes: Double = 0, zone: TimeZone = HistorySearchTests.zone, secure: Bool = false,
        app: String? = nil
    ) throws -> String {
        let id = try store.begin(
            DictationStart(
                startedAt: Self.base.addingTimeInterval(days * 86_400 + minutes * 60), timeZone: zone,
                target: DictationTarget(appName: app, isSecure: secure ? true : nil)))
        if let text { try store.recordInsertion(id, InsertionRecord(finalText: text)) }
        return id
    }

    private func ids(_ query: String = "", days: HistoryDays? = HistorySearchTests.week, limit: Int = 50) throws -> [String] {
        try store.historyMatches(limit: limit, query: query, days: days, includingAudioOnly: true).takes.map(\.id)
    }

    @Test func theRangeAppliesBeforeTheLimit() throws {
        let older = try take("budget one", minutes: 1)
        let middle = try take("budget two", minutes: 2)
        let newest = try take("budget three", minutes: 3)
        for n in 0..<60 { try take("budget later", days: 10, minutes: Double(n)) }
        #expect(try ids(limit: 2) == [newest, middle])
        #expect(try ids("budget", limit: 3) == [newest, middle, older])
        #expect(try ids("what did I say about the budget", limit: 2) == [newest, middle])
    }

    @Test func aTakeBelongsToTheDayWhereItWasMade() throws {
        // 9 p.m. on the 5th in New York is already the 6th in Tokyo.
        let tokyo = try take("from tokyo", days: -4, minutes: 9 * 60, zone: TimeZone(identifier: "Asia/Tokyo")!)
        try take("from home", days: -4, minutes: 9 * 60)
        #expect(try ids() == [tokyo])
    }

    @Test func secureClearedAndEmptyTakesNeverAppear() throws {
        let kept = try take("the budget stands")
        try take("budget password", secure: true)
        try take("   ", minutes: 1)
        for query in ["", "budget", "what did I say about the budget"] {
            #expect(try ids(query) == [kept], "\(query)")
            #expect(try ids(query, days: nil) == [kept], "\(query)")
        }
        try store.clearHistory()
        for query in ["", "budget", "what did I say about the budget"] {
            #expect(try ids(query).isEmpty, "\(query)")
        }
    }

    @Test func wordsInsideTextWithoutSpacesKeepTheRange() throws {
        let inside = try take("今日は予算会議です")
        try take("予算会議の続き", days: 20)
        #expect(try ids("会議") == [inside])
        #expect(try ids("what did I say about the 会議") == [inside])
        #expect(try ids("会議", days: nil).count == 2)
    }

    @Test func audioOnlyRowsKeepTheRange() throws {
        func audio(days: Double) throws -> String {
            let id = try take(nil, days: days)
            try store.recordCapture(id, CaptureRecord(audioPath: "/tmp/\(id).wav"))
            try store.recordInsertion(id, InsertionRecord(finalText: "", keepsText: false))
            return id
        }
        let inside = try audio(days: 0)
        _ = try audio(days: 30)
        #expect(try ids() == [inside])
        #expect(try ids(days: nil).count == 2)
        #expect(try ids("budget").isEmpty)
    }

    @Test func aPlainQuestionSearchesAgainOnlyWhenNothingMatched() throws {
        let budget = try take("The budget is due Friday")
        let found = try store.historyMatches(limit: 10, query: "what did I say about the budget")
        #expect(found.takes.map(\.id) == [budget])
        #expect(found.plainWords == ["budget"])

        let literal = try take("what did I say about the budget, she asked", minutes: 5)
        let exact = try store.historyMatches(limit: 10, query: "what did I say about the budget")
        #expect(exact.takes.map(\.id) == [literal])
        #expect(exact.plainWords.isEmpty)

        let nothing = try store.historyMatches(limit: 10, query: "what did I say about the zebra")
        #expect(nothing.takes.isEmpty && nothing.plainWords.isEmpty)
        // Nothing left to search for, so the takes are not all listed.
        let empty = try store.historyMatches(limit: 10, query: "where did we talk about")
        #expect(empty.takes.isEmpty && empty.plainWords.isEmpty)
    }

    @Test func theSearchOtherCallersUseIsUnchanged() throws {
        try take("The budget is due Friday", days: -400)
        #expect(try store.recentTakes(limit: 20, query: "what did I say about the budget").isEmpty)
        #expect(try store.recentTakes(limit: 20, query: "budget").count == 1)
    }

    @Test func theSavedRecordingsWatchSeesTextExpire() async throws {
        let id = try take(nil)
        try store.recordTranscription(
            id, TranscriptionRecord(transcription: Transcription(text: "raw", processingSeconds: 0.1, engineID: "t"), rawText: "raw"))
        try store.finish(id, status: .failed)
        let seen = Mutex(0)
        let observation = store.observeSavedRecordings(
            before: Self.base.addingTimeInterval(60), onError: { _ in }, onChange: { seen.withLock { $0 += 1 } })
        defer { observation.cancel() }
        await pollUntil { seen.withLock { $0 } == 1 }
        try store.pruneText(olderThan: Self.base.addingTimeInterval(60))
        await pollUntil(deadline: .seconds(3)) { seen.withLock { $0 } == 2 }
    }

    @Test func theLiveListKeepsTheRangeAndThePlainWords() async throws {
        let id = try take("The budget is due")
        try take("budget next month", days: 30)
        let seen = Seen()
        let observation = store.observeHistory(
            limit: 10, query: "what did I say about the budget", days: Self.week, onError: { _ in },
            onChange: { seen.add($0) })
        defer { observation.cancel() }
        await pollUntil { !seen.all.isEmpty }
        #expect(seen.all.last?.takes.map(\.id) == [id] && seen.all.last?.plainWords == ["budget"])
        try store.delete(id)
        await pollUntil { seen.all.last?.takes.isEmpty == true }
        #expect(seen.all.last?.plainWords == [])
    }
}
