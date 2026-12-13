import Foundation
import GRDB
import Testing
@testable import MouthtypeCore

@Suite struct TranscriptHistoryTests {
    private func makeDatabase(_ rows: [(id: String, at: Double, raw: String?, det: String?, final: String?)]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString).sqlite")
        let queue = try DatabaseQueue(path: url.path)
        try queue.write { db in
            try db.execute(
                sql: """
                    CREATE TABLE dictation (
                        id TEXT PRIMARY KEY NOT NULL, started_at REAL NOT NULL,
                        raw_text TEXT, det_text TEXT, final_text TEXT
                    )
                    """)
            for row in rows {
                try db.execute(
                    sql: "INSERT INTO dictation (id, started_at, raw_text, det_text, final_text) VALUES (?, ?, ?, ?, ?)",
                    arguments: [row.id, row.at, row.raw, row.det, row.final])
            }
        }
        return url
    }

    private let rows: [(id: String, at: Double, raw: String?, det: String?, final: String?)] = [
        ("a", 100, "first", "first.", "First."),
        ("b", 200, "second", nil, nil),
        ("c", 300, nil, "skipped", "skipped"),
        ("d", 400, "", "skipped", "skipped"),
        ("e", 500, "fifth", "fifth.", nil),
    ]

    @Test func returnsEntriesWithRawTextOldestFirst() throws {
        let url = try makeDatabase(rows)
        defer { try? FileManager.default.removeItem(at: url) }
        let entries = try TranscriptHistory.entries(at: url)
        #expect(entries.map(\.id) == ["a", "b", "e"])
        #expect(entries[0] == HistoryEntry(id: "a", startedAt: Date(timeIntervalSince1970: 100), rawText: "first", detText: "first.", finalText: "First."))
        #expect(entries[1].detText == nil && entries[1].finalText == nil)
    }

    @Test func limitKeepsTheNewestEntriesStillOldestFirst() throws {
        let url = try makeDatabase(rows)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try TranscriptHistory.entries(at: url, limit: 2).map(\.id) == ["b", "e"])
    }

    @Test func sinceIsInclusive() throws {
        let url = try makeDatabase(rows)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try TranscriptHistory.entries(at: url, since: Date(timeIntervalSince1970: 200)).map(\.id) == ["b", "e"])
        #expect(try TranscriptHistory.entries(at: url, limit: 1, since: Date(timeIntervalSince1970: 200)).map(\.id) == ["e"])
        #expect(try TranscriptHistory.entries(at: url, since: Date(timeIntervalSince1970: 501)).isEmpty)
    }

    @Test func readingLeavesTheDatabaseUnchangedAndFailsForAMissingDatabase() throws {
        let url = try makeDatabase(rows)
        defer { try? FileManager.default.removeItem(at: url) }
        let before = try Data(contentsOf: url)
        _ = try TranscriptHistory.entries(at: url)
        #expect(try Data(contentsOf: url) == before)

        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString).sqlite")
        #expect(throws: (any Error).self) { try TranscriptHistory.entries(at: missing) }
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }
}
