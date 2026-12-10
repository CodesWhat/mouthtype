import Foundation
import Synchronization
import GRDB
import Testing
@testable import MouthtypeCore

@Suite struct TranscriptStoreRecoveryTests {
    private struct DamagedFixture {
        var dir: URL
        var url: URL
        var audio: URL
        var recording: URL
        var id: String
    }

    /// A history with one searchable take and one secure take whose search index has been damaged on disk.
    private func makeDamagedFixture(damagesContent: Bool) throws -> DamagedFixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-fts-recovery-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("history.sqlite")
        let audio = dir.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        let recording = audio.appendingPathComponent("kept.wav")
        try Data("recording".utf8).write(to: recording)
        var id = ""
        var segment = Data()
        var contentPage = 0
        var pageSize = 0
        do {
            let store = try TranscriptStore(url: url)
            id = try store.begin(DictationStart(startedAt: Date(timeIntervalSince1970: 1_000)))
            try store.recordInsertion(id, InsertionRecord(finalText: "spoken words"))
            #expect(try store.recentTakes(limit: 5, query: "spoken").map(\.id) == [id])
            let secure = try store.begin(DictationStart(startedAt: Date(timeIntervalSince1970: 1_001)))
            try store.recordInsertion(secure, InsertionRecord(finalText: "confidential phrase", target: DictationTarget(isSecure: true)))
            segment = try store.pool.read { db in
                contentPage = try #require(try Int.fetchOne(db, sql: "SELECT rootpage FROM sqlite_master WHERE name = 'take_search_content'"))
                pageSize = try #require(try Int.fetchOne(db, sql: "PRAGMA page_size"))
                return try #require(try Data.fetchOne(db, sql: "SELECT block FROM take_search_data WHERE id > 10 ORDER BY id LIMIT 1"))
            }
        }
        var bytes = try Data(contentsOf: url)
        let range = try #require(bytes.range(of: segment))
        #expect(bytes.range(of: segment, in: range.upperBound..<bytes.endIndex) == nil)
        bytes.replaceSubrange(range, with: Data(repeating: 0, count: segment.count))
        if damagesContent {
            let pageStart = (contentPage - 1) * pageSize
            let contentRange = try #require(bytes.range(of: Data("spoken words".utf8), in: pageStart..<(pageStart + pageSize)))
            bytes.replaceSubrange(contentRange, with: Data("broken words".utf8))
        }
        try bytes.write(to: url)
        return DamagedFixture(dir: dir, url: url, audio: audio, recording: recording, id: id)
    }

    @Test(arguments: [false, true]) func damagedSearchIndexIsRepairedWithoutQuarantiningHistory(damagesContent: Bool) throws {
        let fixture = try makeDamagedFixture(damagesContent: damagesContent)
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let (url, audio, recording, id) = (fixture.url, fixture.audio, fixture.recording, fixture.id)
        let outcome = TranscriptStoreOpener.open(url: url, audioDirectory: audio)
        #expect(outcome.failure == nil)
        #expect(outcome.quarantinedTo == nil)
        let store = try #require(outcome.store)
        try store.verifySearchIndex()
        #expect(try store.dictation(id: id)?.finalText == "spoken words")
        #expect(try Data(contentsOf: recording) == Data("recording".utf8))
        #expect(try store.recentTakes(limit: 5, query: "spoken").map(\.id) == [id])
        #expect(try store.recentTakes(limit: 5, query: "confidential").isEmpty)
        #expect(try store.recentTakes(limit: 5, query: "broken").isEmpty)
        let next = try store.begin(DictationStart(startedAt: Date(timeIntervalSince1970: 2_000)))
        try store.recordInsertion(next, InsertionRecord(finalText: "subsequent words"))
        #expect(try store.recentTakes(limit: 5, query: "subsequent").map(\.id) == [next])
        try store.recordInsertion(next, InsertionRecord(finalText: "private phrase", target: DictationTarget(isSecure: true)))
        #expect(try store.recentTakes(limit: 5, query: "private").isEmpty)
    }

    @Test func openingDoesNotRunTheIntegrityCheck() throws {
        let fixture = try makeDamagedFixture(damagesContent: true)
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let outcome = TranscriptStoreOpener.open(url: fixture.url, audioDirectory: fixture.audio)
        let store = try #require(outcome.store)
        // The check hasn't run: the doctored text is still in the index, and the first take still records.
        #expect(try store.recentTakes(limit: 5, query: "spoken").map(\.id) == [fixture.id])
        let next = try store.begin(DictationStart(startedAt: Date(timeIntervalSince1970: 2_000)))
        try store.recordInsertion(next, InsertionRecord(finalText: "subsequent words"))
        #expect(try store.recentTakes(limit: 5, query: "subsequent").map(\.id) == [next])
        try store.verifySearchIndex()
        #expect(try store.recentTakes(limit: 5, query: "spoken").map(\.id) == [fixture.id])
        #expect(try store.recentTakes(limit: 5, query: "broken").isEmpty)
    }

    @Test func aWriteThatHitsADamagedIndexRepairsItAndRetries() throws {
        let fixture = try makeDamagedFixture(damagesContent: false)
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let store = try TranscriptStore(url: fixture.url)
        // No integrity check has run. Whichever of these first touches the damaged segment must repair it, not throw.
        let next = try store.begin(DictationStart(startedAt: Date(timeIntervalSince1970: 2_000)))
        try store.recordInsertion(fixture.id, InsertionRecord(finalText: "spoken words again"))
        try store.recordInsertion(next, InsertionRecord(finalText: "subsequent words"))
        #expect(try store.recentTakes(limit: 5, query: "spoken").map(\.id) == [fixture.id])
        #expect(try store.recentTakes(limit: 5, query: "subsequent").map(\.id) == [next])
        #expect(try store.recentTakes(limit: 5, query: "confidential").isEmpty)
    }

    @Test func aSearchThatHitsADamagedIndexRepairsItAndRetries() throws {
        let fixture = try makeDamagedFixture(damagesContent: false)
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let store = try TranscriptStore(url: fixture.url)
        #expect(try store.recentTakes(limit: 5, query: "spoken").map(\.id) == [fixture.id])
        #expect(try store.recentTakes(limit: 5, query: "confidential").isEmpty)
    }

    private final class Attempts: Sendable {
        private let value = Mutex(0)
        var count: Int { value.withLock { $0 } }
        func bump() { value.withLock { $0 += 1 } }
    }

    private func failingRebuild(_ attempts: Attempts) -> @Sendable (Database) throws -> Void {
        { _ in
            attempts.bump()
            throw DatabaseError(resultCode: .SQLITE_CORRUPT, message: "damage outside the search index")
        }
    }

    @Test func aWriteWhoseRebuildHitsCorruptionTriesOnceAndThrows() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-fts-recovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let attempts = Attempts()
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"), rebuild: failingRebuild(attempts))
        #expect(throws: DatabaseError.self) {
            try store.writing { _ in throw DatabaseError(resultCode: .SQLITE_CORRUPT) }
        }
        #expect(attempts.count == 1)
    }

    @Test func aFailedRebuildInTheIdleCheckThrowsOnceWithoutRecursing() throws {
        let fixture = try makeDamagedFixture(damagesContent: true)
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let attempts = Attempts()
        let store = try TranscriptStore(url: fixture.url, rebuild: failingRebuild(attempts))
        #expect(throws: DatabaseError.self) { try store.verifySearchIndex() }
        #expect(attempts.count == 1)
    }
}
