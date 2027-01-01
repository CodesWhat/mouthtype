import Foundation
import GRDB
import Testing
@testable import MouthtypeCore

@Suite struct TranscriptStoreTests {
    @Test func savingARerunKeepsTheOriginalAndReplacesOnlyThePreviousRerun() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try store.begin(DictationStart(startedAt: Self.noon))
        try store.recordInsertion(id, InsertionRecord(finalText: "Original take"))
        let before = try store.dictation(id: id)
        #expect(try store.saveRerun(id: id, original: "Original take", text: "First pass"))
        #expect(try store.recentTakes(limit: 1).first?.rerunText == "First pass")
        #expect(try store.saveRerun(id: id, original: "Original take", text: "Second pass"))

        let reopened = try TranscriptStore(url: dir.appendingPathComponent("nested/mouthtype.sqlite"))
        let take = try #require(reopened.recentTakes(limit: 1).first)
        #expect(take.finalText == "Original take")
        #expect(take.rerunText == "Second pass")
        #expect(try reopened.dictation(id: id) == before)
    }

    @Test func changedAbsentAndUnfinishedOriginalsRejectReruns() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try store.begin(DictationStart(startedAt: Self.noon))
        #expect(try !store.saveRerun(id: id, original: "Original", text: "Rerun"))
        try store.recordInsertion(id, InsertionRecord(finalText: "Original"))
        #expect(try !store.saveRerun(id: id, original: "Original", text: "  "))
        #expect(try store.saveRerun(id: id, original: "Original", text: "Rerun"))
        try store.recordInsertion(id, InsertionRecord(finalText: "Edited"))
        #expect(try store.recentTakes(limit: 1).first?.rerunText == nil)
        #expect(try !store.saveRerun(id: id, original: "Original", text: "Stale rerun"))
        try store.delete(id)
        #expect(try !store.saveRerun(id: id, original: "Edited", text: "Rerun after deletion"))
    }

    @Test(arguments: ["prune", "clear", "secure", "paused"])
    func removingTheOriginalAlsoScrubsTheRerun(_ action: String) throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try store.begin(DictationStart(startedAt: Self.noon))
        try store.recordInsertion(id, InsertionRecord(finalText: "Original"))
        #expect(try store.saveRerun(id: id, original: "Original", text: "Rerun"))
        switch action {
        case "prune": try store.pruneText(olderThan: Self.noon.addingTimeInterval(1))
        case "clear": try store.clearHistory()
        case "secure":
            // Even when an older writer only marks the take as secure.
            try store.pool.write { db in
                try db.execute(sql: "UPDATE dictation SET is_secure = 1 WHERE id = ?", arguments: [id])
            }
        case "paused": try store.recordInsertion(id, InsertionRecord(finalText: "Original", keepsText: false))
        default: Issue.record("Unexpected scrub case")
        }

        #expect(
            try store.pool.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM dictation WHERE id = ? AND rerun_text IS NULL", arguments: [id])
            } == 1)
        #expect(try !store.saveRerun(id: id, original: "Original", text: "Stale rerun"))
    }

    @Test func beginSavesTheLanguageAndAutoCandidatesAndCaptureKeepsThem() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let explicit = try store.begin(DictationStart(startedAt: Self.noon, language: "es"))
        let auto = try store.begin(DictationStart(startedAt: Self.noon, languageCandidates: ["es", "en"]))
        let plain = try store.begin(DictationStart(startedAt: Self.noon, languageCandidates: []))
        #expect(try store.dictation(id: explicit)?.language == "es")
        #expect(try store.dictation(id: explicit)?.languageCandidates == nil)
        #expect(try store.dictation(id: auto)?.language == nil)
        #expect(try store.dictation(id: auto)?.languageCandidates == "es,en")
        #expect(try store.dictation(id: plain)?.languageCandidates == nil)
        try store.recordCapture(auto, CaptureRecord(languageCandidates: ["es", "en"]))
        try store.recordCapture(explicit, CaptureRecord(language: "es"))
        #expect(try store.dictation(id: auto)?.languageCandidates == "es,en")
        #expect(try store.dictation(id: explicit)?.language == "es")
    }

    @Test func historySearchIncludesRawTextAndTracksRawOnlyChanges() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try store.begin(DictationStart(startedAt: Self.noon))
        try store.pool.write { db in
            try db.execute(sql: "UPDATE dictation SET raw_text = ? WHERE id = ?", arguments: ["original wording", id])
        }
        try store.recordInsertion(id, InsertionRecord(finalText: "Cleaned text"))
        #expect(try store.recentTakes(limit: 5, query: "original").map(\.finalText) == ["Cleaned text"])
        try store.pool.write { db in
            try db.execute(sql: "UPDATE dictation SET raw_text = ? WHERE id = ?", arguments: ["revised wording", id])
        }
        #expect(try store.recentTakes(limit: 5, query: "original").isEmpty)
        #expect(try store.recentTakes(limit: 5, query: "revised").map(\.id) == [id])
        try store.recordInsertion(id, InsertionRecord(finalText: "Cleaned text", target: DictationTarget(isSecure: true)))
        #expect(try store.recentTakes(limit: 5, query: "revised").isEmpty)
        try store.pool.read { db in
            let count = try Int.fetchOne(db, sql: "SELECT count(*) FROM take_search WHERE take_search MATCH ?", arguments: ["revised"])
            #expect(count == 0)
        }
    }

    @Test func historySearchBackfillsAnExistingDatabase() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-search-upgrade-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("history.sqlite")
        do {
            let queue = try DatabaseQueue(path: url.path)
            try TranscriptStore.migrator.migrate(queue, upTo: "v3")
            try queue.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO dictation(id, started_at, utc_offset_s, local_day, mode, trigger, status, raw_text, final_text, is_secure)
                        VALUES ('old', 100, 0, '2026-10-31', 'dictation', 'hotkey', 'inserted', 'original phrase', 'older agenda', 0),
                               ('secret', 101, 0, '2026-10-31', 'dictation', 'hotkey', 'inserted', 'private phrase', 'private agenda', 1)
                        """)
            }
        }
        let store = try TranscriptStore(url: url)
        #expect(try store.recentTakes(limit: 5, query: "agenda").map(\.id) == ["old"])
        #expect(try store.recentTakes(limit: 5, query: "phrase").map(\.id) == ["old"])
        #expect(try store.dictation(id: "old")?.finalText == "older agenda")
        try store.pool.read { db in
            let count = try Int.fetchOne(db, sql: "SELECT count(*) FROM take_search")
            #expect(count == 1)
        }
    }

    @Test func historySearchFindsOlderTakesAndTreatsInputAsWords() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = try store.begin(DictationStart(startedAt: Self.noon, target: DictationTarget(appName: "Notes")))
        try store.recordInsertion(old, InsertionRecord(finalText: "Café planning agenda"))
        for n in 1...55 {
            let id = try store.begin(DictationStart(startedAt: Self.noon.addingTimeInterval(Double(n))))
            try store.recordInsertion(id, InsertionRecord(finalText: "new take"))
        }
        #expect(try store.recentTakes(limit: 50, query: "CAFE plan").map(\.id) == [old])
        #expect(try store.recentTakes(limit: 50, query: "Notes agenda").map(\.id) == [old])
        #expect(try store.recentTakes(limit: 50, query: "\" OR *").isEmpty)
        #expect(try store.recentTakes(limit: 50, query: "***").isEmpty)
        #expect(try store.recentTakes(limit: 2, query: "  ").count == 2)
    }

    @Test func historySearchFindsWordsInsideTextWithoutSpaces() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try start(store)
        try store.recordInsertion(id, InsertionRecord(finalText: "明天早上我要去市场买面包"))
        let secret = try start(store)
        try store.recordInsertion(secret, InsertionRecord(finalText: "市场", target: DictationTarget(isSecure: true)))
        #expect(try store.recentTakes(limit: 5, query: "市场").map(\.id) == [id])
        #expect(try store.recentTakes(limit: 5, query: "市场 面包").map(\.id) == [id])
        #expect(try store.recentTakes(limit: 5, query: "市场 牛奶").isEmpty)
    }

    @Test func historySearchStillFoldsOtherWordsBesideOneWithoutSpaces() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try start(store)
        try store.recordInsertion(id, InsertionRecord(finalText: "Über den 会議"))
        #expect(try store.recentTakes(limit: 5, query: "über 会議").map(\.id) == [id])
        #expect(try store.recentTakes(limit: 5, query: "uber 会議").map(\.id) == [id])
        #expect(try store.recentTakes(limit: 5, query: "unter 会議").isEmpty)
        // A term the index can't take, punctuation alone, leaves the other one to match.
        #expect(try store.recentTakes(limit: 5, query: "- 会議").map(\.id) == [id])
    }

    @Test func historySearchTracksEditsSecureRowsAndDeletion() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try store.begin(DictationStart(startedAt: Self.noon))
        try store.recordInsertion(id, InsertionRecord(finalText: "oldword"))
        #expect(try store.recentTakes(limit: 5, query: "oldword").map(\.id) == [id])
        try store.recordInsertion(id, InsertionRecord(finalText: "newword"))
        #expect(try store.recentTakes(limit: 5, query: "oldword").isEmpty)
        #expect(try store.recentTakes(limit: 5, query: "newword").map(\.id) == [id])
        try store.recordInsertion(id, InsertionRecord(finalText: "secretword", target: DictationTarget(isSecure: true)))
        #expect(try store.recentTakes(limit: 5, query: "secretword").isEmpty)
        try store.pool.read { db in
            let count = try Int.fetchOne(db, sql: "SELECT count(*) FROM take_search")
            #expect(count == 0)
        }
        let publicID = try store.begin(DictationStart(startedAt: Self.noon))
        try store.recordInsertion(publicID, InsertionRecord(finalText: "deleteword"))
        try store.delete(publicID)
        #expect(try store.recentTakes(limit: 5, query: "deleteword").isEmpty)
    }

    @Test func lastTranscriptSkipsEmptyAndSecureRowsEvenAfterManyAttempts() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try store.lastTranscript() == nil)
        let first = try store.begin(DictationStart(startedAt: Self.noon))
        try store.recordInsertion(first, InsertionRecord(finalText: "Keep this text"))
        for n in 1...30 {
            let id = try store.begin(DictationStart(startedAt: Self.noon.addingTimeInterval(Double(n))))
            try store.recordInsertion(id, InsertionRecord(finalText: n == 30 ? "private" : "", target: DictationTarget(isSecure: true)))
        }
        #expect(try store.lastTranscript() == "Keep this text")
    }

    @Test func lastTranscriptWalksTheChronologicalIndexWithoutSorting() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        for n in 0..<50 {
            let id = try store.begin(DictationStart(startedAt: Self.noon.addingTimeInterval(Double(n))))
            try store.recordInsertion(id, InsertionRecord(finalText: "take \(n)"))
        }
        let plan = try store.pool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + TranscriptStore.lastTranscriptSQL, arguments: [DictationStatus.inserted])
                .map { $0["detail"] as String }.joined(separator: " | ")
        }
        #expect(plan.contains("USING INDEX dictation_dictated"), "plan: \(plan)")
        #expect(!plan.contains("USE TEMP B-TREE FOR ORDER BY"), "plan: \(plan)")
        #expect(try store.lastTranscript() == "take 49")
    }

    @Test func latencySummaryWalksTheChronologicalIndexWithoutSorting() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try store.pool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + TranscriptStore.latencySQL, arguments: [DictationStatus.inserted, 50])
                .map { $0["detail"] as String }.joined(separator: " | ")
        }
        #expect(plan.contains("USING INDEX dictation_dictated"), "plan: \(plan)")
        #expect(!plan.contains("USE TEMP B-TREE FOR ORDER BY"), "plan: \(plan)")
    }

    @Test func lastTranscriptPassesNewerFailedBlankAndSecureRowsToReachTheLatestUsableOne() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let older = try store.begin(DictationStart(startedAt: Self.noon))
        try store.recordInsertion(older, InsertionRecord(finalText: "older usable"))
        let latest = try store.begin(DictationStart(startedAt: Self.noon.addingTimeInterval(10)))
        try store.recordInsertion(latest, InsertionRecord(finalText: "latest usable"))
        // Everything below is newer than the row that should win.
        let failed = try store.begin(DictationStart(startedAt: Self.noon.addingTimeInterval(20)))
        try store.recordInsertion(failed, InsertionRecord(finalText: "failed text"))
        try store.finish(failed, status: .failed, errorMessage: "paste failed")
        let blank = try store.begin(DictationStart(startedAt: Self.noon.addingTimeInterval(30)))
        try store.recordInsertion(blank, InsertionRecord(finalText: "   "))
        let empty = try store.begin(DictationStart(startedAt: Self.noon.addingTimeInterval(40)))
        try store.recordInsertion(empty, InsertionRecord(finalText: ""))
        let secure = try store.begin(DictationStart(startedAt: Self.noon.addingTimeInterval(50)))
        try store.recordInsertion(secure, InsertionRecord(finalText: "secret", target: DictationTarget(isSecure: true)))
        let unfinished = try store.begin(DictationStart(startedAt: Self.noon.addingTimeInterval(60)))
        _ = unfinished
        try store.pool.read { db in
            let failedStatus = try String.fetchOne(db, sql: "SELECT status FROM dictation WHERE id = ?", arguments: [failed])
            #expect(failedStatus == DictationStatus.failed.rawValue)
            let failedText = try String.fetchOne(db, sql: "SELECT final_text FROM dictation WHERE id = ?", arguments: [failed])
            #expect(failedText == "failed text")
        }
        #expect(try store.lastTranscript() == "latest usable")
    }

    @Test func recentTakesFiltersInSqlAndHonoursTheLimit() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        for n in 0..<8 {
            let id = try store.begin(DictationStart(startedAt: Self.noon.addingTimeInterval(Double(n))))
            let text = n == 7 ? "   " : "take \(n)"
            try store.recordInsertion(id, InsertionRecord(finalText: text, target: DictationTarget(isSecure: n == 6 ? true : nil)))
        }
        let takes = try store.recentTakes(limit: 3)
        #expect(takes.map(\.finalText) == ["take 5", "take 4", "take 3"])
    }

    private static let utc = TimeZone(identifier: "UTC")!
    /// 2026-10-12 12:00:00 UTC
    private static let noon = Date(timeIntervalSince1970: 1_791_806_400)

    private func makeStore() throws -> (TranscriptStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-test-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("nested/mouthtype.sqlite")
        return (try TranscriptStore(url: url), dir)
    }

    private func start(_ store: TranscriptStore, at date: Date = noon, zone: TimeZone = utc) throws -> String {
        try store.begin(DictationStart(startedAt: date, timeZone: zone))
    }

    /// Inserts a finished dictation with the given numbers.
    @discardableResult
    private func dictate(
        _ store: TranscriptStore, at date: Date, words: Int, audioMs: Int?, voicedMs: Int? = nil
    ) throws -> String {
        let id = try start(store, at: date)
        try store.recordCapture(id, CaptureRecord(audioMs: audioMs, voicedMs: voicedMs))
        try store.recordInsertion(id, InsertionRecord(finalText: Array(repeating: "word", count: words).joined(separator: " ")))
        return id
    }

    @Test func migrationCreatesTheSchema() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pool = try DatabasePool(path: dir.appendingPathComponent("nested/mouthtype.sqlite").path)
        let (tables, indexes, columns, migrations) = try pool.read { db in
            (
                try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'"),
                try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'"),
                try db.columns(in: "dictation").map(\.name),
                try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations")
            )
        }
        #expect(tables.contains("dictation") && tables.contains("edit_op"))
        #expect(indexes.contains("dictation_local_day") && indexes.contains("dictation_started_at") && indexes.contains("dictation_status"))
        #expect(
            migrations == [
                "v1", "v2", "v3", "v4-history-search", "v5-scrub-secure-takes", "v6-achievement-covering-index",
                "v7-language-candidates", "v8-take-rerun", "v9-imported-history", "v10-translated-takes",
            ])
        #expect(indexes.contains("dictation_stats"))
        #expect(tables.contains("correction"))
        for column in [
            "id", "started_at", "utc_offset_s", "local_day", "first_nonzero_ms", "word_timings_json", "raw_text",
            "det_text", "final_text", "prompt_sha", "is_secure", "paste_receipt_ms", "retry_of", "os_version", "error_message",
        ] {
            #expect(columns.contains(column), "missing \(column)")
        }
        #expect(!columns.contains { $0.contains("field") && $0.contains("text") })
        _ = store
    }

    @Test func v7AddsLanguageCandidatesWithoutLosingOlderRows() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("mouthtype.sqlite")
        let pool = try DatabasePool(path: url.path)
        try TranscriptStore.migrator.migrate(pool, upTo: "v6-achievement-covering-index")
        try pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO dictation (id, started_at, utc_offset_s, local_day, mode, trigger, status, final_text, language)
                    VALUES ('old', 1, 0, '2026-10-12', 'hold', 'fn', 'inserted', 'text', 'es')
                    """)
            #expect(try !db.columns(in: "dictation").map(\.name).contains("language_candidates"))
        }
        try pool.close()

        let store = try TranscriptStore(url: url)
        let old = try #require(try store.dictation(id: "old"))
        #expect(old.finalText == "text" && old.language == "es" && old.languageCandidates == nil)
    }

    @Test func v2AddsTheCorrectionTableWithoutLosingV1Rows() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("mouthtype.sqlite")
        let pool = try DatabasePool(path: url.path)
        try TranscriptStore.migrator.migrate(pool, upTo: "v1")
        try pool.write { db in
            for n in 0..<3 {
                try db.execute(
                    sql: """
                        INSERT INTO dictation (id, started_at, utc_offset_s, local_day, mode, trigger, status, final_text)
                        VALUES (?, 1, 0, '2026-10-12', 'hold', 'fn', 'inserted', ?)
                        """, arguments: ["old-\(n)", "text \(n)"])
            }
            #expect(try !db.tableExists("correction"))
        }
        try pool.close()

        let store = try TranscriptStore(url: url)
        #expect(try store.recent(limit: 10).count == 3)
        #expect(try store.dictation(id: "old-1")?.finalText == "text 1")
        let id = try store.recordCorrectionOffer(dictationID: "old-1", heard: "Hove", corrected: "Hov")
        #expect(try store.corrections(dictationID: "old-1").count == 1 && id > 0)
    }

    @Test func correctionOffersAndOutcomesAreRecordedAndTheDictationTextIsUntouched() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try dictate(store, at: Self.noon, words: 4, audioMs: 1000)
        let before = try #require(try store.dictation(id: id))
        let first = try store.recordCorrectionOffer(dictationID: id, heard: "Hove", corrected: "Hov", at: Self.noon)
        let second = try store.recordCorrectionOffer(dictationID: id, kind: .forget, heard: "hove", corrected: "Hov", at: Self.noon)
        var rows = try store.corrections(dictationID: id)
        #expect(rows.map(\.accepted) == [nil, nil] && rows.map(\.kind) == [.remember, .forget])
        #expect(rows[0].heard == "Hove" && rows[0].corrected == "Hov" && rows[0].createdAt == Self.noon.timeIntervalSince1970)
        try store.recordCorrectionOutcome(first, accepted: true)
        try store.recordCorrectionOutcome(second, accepted: false)
        rows = try store.corrections(dictationID: id)
        #expect(rows.map(\.accepted) == [true, false])
        #expect(try store.dictation(id: id) == before)
    }

    @Test func correctionsFollowTheirDictationAndNeedOne() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: (any Error).self) { try store.recordCorrectionOffer(dictationID: "missing", heard: "a", corrected: "b") }
        let id = try dictate(store, at: Self.noon, words: 4, audioMs: 1000)
        try store.recordCorrectionOffer(dictationID: id, heard: "a", corrected: "b")
        try store.delete(id)
        #expect(try store.corrections(dictationID: id).isEmpty)
    }

    @Test func recordLockUpdatesModeAndTriggerOnTheOpenRow() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try start(store)
        var row = try #require(try store.dictation(id: id))
        #expect(row.mode == "hold" && row.trigger == "fn")
        try store.recordLock(id, mode: .handsFree, trigger: .doubleTap)
        row = try #require(try store.dictation(id: id))
        #expect(row.mode == "hands_free" && row.trigger == "double_tap")
        try store.recordLock(id, mode: .handsFree, trigger: .fnSpace)
        #expect(try store.dictation(id: id)?.trigger == "fn_space")
        #expect(throws: TranscriptStoreError.self) { try store.recordLock("missing", mode: .handsFree, trigger: .fnSpace) }
    }

    @Test func reopeningRunsNoMigrationTwice() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try dictate(store, at: Self.noon, words: 3, audioMs: 1000)
        let before = try #require(try store.dictation(id: id))
        let reopened = try TranscriptStore(url: dir.appendingPathComponent("nested/mouthtype.sqlite"))
        #expect(try reopened.dictation(id: id) == before)
        let migrations = try reopened.pool.read { try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations") }
        #expect(
            migrations == [
                "v1", "v2", "v3", "v4-history-search", "v5-scrub-secure-takes", "v6-achievement-covering-index",
                "v7-language-candidates", "v8-take-rerun", "v9-imported-history", "v10-translated-takes",
            ])
    }

    @Test func stagedLifecycleRoundTrips() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let aest = try #require(TimeZone(identifier: "Australia/Sydney"))
        let id = try store.begin(
            DictationStart(
                startedAt: Self.noon, timeZone: aest, mode: .hold, trigger: .fn,
                target: DictationTarget(bundleID: "com.apple.Notes", appName: "Notes", isSecure: false),
                appVersion: "0.1.0", osVersion: "26.0"
            ))
        var row = try #require(try store.dictation(id: id))
        #expect(row.status == .started)
        #expect(row.localDay == "2026-10-12")
        #expect(row.utcOffsetS == 39_600)
        #expect(row.appBundleId == "com.apple.Notes" && row.isSecure == false)
        #expect(row.startedAt == Self.noon.timeIntervalSince1970)

        try store.recordCapture(
            id,
            CaptureRecord(
                captureStartMs: 12, firstSampleMs: 30, firstNonzeroMs: 45, keyUpMs: 2_100, audioMs: 2_000, voicedMs: 1_400,
                audioPath: "/x/audio/\(id).wav", inputDeviceUID: "uid", inputDeviceName: "MacBook Mic", inputTransport: "built-in",
                sampleRateHz: 16_000, rmsDb: -30, peakDb: -6, noiseFloorDb: -60
            ))
        row = try #require(try store.dictation(id: id))
        #expect(row.status == .recorded)
        #expect(row.firstNonzeroMs == 45 && row.audioMs == 2_000 && row.noiseFloorDb == -60)

        let words = [WordTiming(word: "hello", start: 0.1, end: 0.4, confidence: 0.9), WordTiming(word: "world", start: 0.5, end: 0.9, confidence: 0.8)]
        try store.recordTranscription(
            id,
            TranscriptionRecord(
                transcription: Transcription(text: "hello world", words: words, confidence: 0.85, processingSeconds: 0.25, engineID: "parakeet-tdt-v3", modelRevision: "rev1"),
                rawText: "hello  world um", asrDoneMs: 2_400, language: "en", boostTerms: ["Mouthtype"]
            ))
        row = try #require(try store.dictation(id: id))
        #expect(row.status == .transcribed)
        #expect(row.asrEngineId == "parakeet-tdt-v3" && row.asrModelRev == "rev1" && row.asrMs == 250)
        #expect(row.wordsRaw == 3 && row.rawText == "hello  world um")
        #expect(try row.wordTimings() == words)
        #expect(row.boostTermsAppliedJson == "[\"Mouthtype\"]")

        try store.recordInsertion(
            id,
            InsertionRecord(
                finalText: "Hello world.", cleanup: CleanupRecord(cleanerID: "apple", ms: 80, outcome: "ok", doneMs: 2_500),
                method: "paste", outcome: "confirmed", focusMoved: false, insertDoneMs: 2_600
            ))
        row = try #require(try store.dictation(id: id))
        #expect(row.status == .inserted)
        #expect(row.finalText == "Hello world." && row.wordsFinal == 2 && row.charsFinal == 12)
        #expect(row.cleanerId == "apple" && row.cleanupOutcome == "ok" && row.insertMethod == "paste" && row.insertDoneMs == 2_600)
        #expect(row.rawText == "hello  world um")

        #expect(try store.recent(limit: 5).map(\.id) == [id])
    }

    @Test func theLanguageIsStoredAndRowsWithoutOneReadAsEnglish() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let german = try start(store)
        let legacy = try start(store)
        let transcription = Transcription(text: "hallo", processingSeconds: 0.1, engineID: "parakeet-tdt-v3")
        try store.recordTranscription(german, TranscriptionRecord(transcription: transcription, rawText: "hallo", language: "de"))
        try store.recordTranscription(legacy, TranscriptionRecord(transcription: transcription, rawText: "hallo"))
        let stored = try #require(try store.dictation(id: german))
        #expect(stored.language == "de" && stored.dictationLanguage == .german)
        let old = try #require(try store.dictation(id: legacy))
        #expect(old.language == nil && old.dictationLanguage == .english)
    }

    @Test func aCancelledRowReopensAndThenCompletes() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try start(store)
        try store.finish(id, status: .cancelled)
        try store.reopen(id)
        #expect(try store.dictation(id: id)?.status == .started)
        try store.recordInsertion(id, InsertionRecord(finalText: "Hello again."))
        #expect(try store.dictation(id: id)?.status == .inserted)
        #expect(try store.dictation(id: id)?.finalText == "Hello again.")
    }

    @Test func aVerdictSettlesTheOutcomeAndTheReceiptAfterTheFact() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try start(store)
        try store.recordInsertion(id, InsertionRecord(finalText: "Hello.", method: "paste", outcome: "unknown", insertDoneMs: 900))
        try store.recordInsertVerdict(id, outcome: "not landed")
        var row = try #require(try store.dictation(id: id))
        #expect(row.insertOutcome == "not landed" && row.pasteReceiptMs == nil && row.finalText == "Hello.")
        try store.recordInsertVerdict(id, outcome: "confirmed", pasteReceiptMs: 41)
        row = try #require(try store.dictation(id: id))
        #expect(row.insertOutcome == "confirmed" && row.pasteReceiptMs == 41 && row.insertDoneMs == 900)
        try store.recordInsertVerdict(id, outcome: "unknown")
        #expect(try store.dictation(id: id)?.pasteReceiptMs == 41)
        #expect(throws: TranscriptStoreError.unknownDictation("nope")) { try store.recordInsertVerdict("nope", outcome: "unknown") }
    }

    @Test func onlyACancelledRowReopens() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try start(store)
        #expect(throws: TranscriptStoreError.notCancelled(.started)) { try store.reopen(id) }
        try store.finish(id, status: .empty)
        #expect(throws: TranscriptStoreError.notCancelled(.empty)) { try store.reopen(id) }
        #expect(throws: TranscriptStoreError.unknownDictation("nope")) { try store.reopen("nope") }
    }

    @Test func cancelledAttemptIsARow() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cancelled = try start(store)
        try store.finish(cancelled, status: .cancelled)
        let failed = try start(store)
        try store.finish(failed, status: .failed, errorMessage: "engine not ready")

        #expect(try store.dictation(id: cancelled)?.status == .cancelled)
        let row = try #require(try store.dictation(id: failed))
        #expect(row.status == .failed && row.errorMessage == "engine not ready")
        #expect(try store.recent(limit: 10).isEmpty)
        #expect(throws: TranscriptStoreError.notTerminal(.inserted)) { try store.finish(cancelled, status: .inserted) }
        #expect(throws: TranscriptStoreError.unknownDictation("nope")) { try store.finish("nope", status: .empty) }
        #expect(throws: TranscriptStoreError.unknownDictation("nope")) { try store.scrubSecureTake("nope") }
    }

    @Test func editOpsCascadeOnDelete() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try start(store)
        let edits = [
            EditOp(stage: "filler", kind: .delete, fromText: "um", wordDelta: -1, position: 1),
            EditOp(stage: "llm", kind: .replace, fromText: "teh", toText: "the", wordDelta: 0, position: 4),
        ]
        try store.appendEdits(id, edits)
        #expect(try store.editOps(id: id) == edits)

        try store.delete(id)
        #expect(try store.dictation(id: id) == nil)
        #expect(try store.editOps(id: id).isEmpty)
        #expect(throws: TranscriptStoreError.unknownDictation(id)) { try store.appendEdits(id, edits) }
    }

    @Test func clearAudioNullsThePath() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try start(store)
        try store.recordCapture(id, CaptureRecord(audioPath: "/x.wav", audioExpiresAt: Self.noon))
        try store.clearAudio(ids: [id])
        let row = try #require(try store.dictation(id: id))
        #expect(row.audioPath == nil && row.audioExpiresAt == nil)
    }

    // MARK: Stats

    @Test func wordsTodayUsesTheInjectedDay() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try dictate(store, at: Self.noon, words: 10, audioMs: 5_000)
        try dictate(store, at: Self.noon.addingTimeInterval(60), words: 5, audioMs: 5_000)
        try dictate(store, at: Self.noon.addingTimeInterval(-86_400), words: 100, audioMs: 5_000)

        #expect(try store.stats(now: Self.noon, timeZone: Self.utc).wordsToday == 15)
        #expect(try store.stats(now: Self.noon.addingTimeInterval(86_400), timeZone: Self.utc).wordsToday == 0)
        #expect(try store.stats(now: Self.noon.addingTimeInterval(-86_400), timeZone: Self.utc).wordsToday == 100)
    }

    @Test func wpmUsesVoicedTimeThenAudioTime() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try dictate(store, at: Self.noon, words: 60, audioMs: 30_000, voicedMs: 20_000)
        try dictate(store, at: Self.noon.addingTimeInterval(10), words: 40, audioMs: 10_000)  // no voiced: audio fallback
        // 100 words over 30 s.
        #expect(try store.stats(now: Self.noon, timeZone: Self.utc).recentWPM == 200)
    }

    @Test func wpmSkipsZeroWordsAndLongAudioAndCapsAtOneHundred() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try store.stats(now: Self.noon, timeZone: Self.utc).recentWPM == 0)

        try dictate(store, at: Self.noon, words: 500, audioMs: 400_000)  // too long, excluded
        let silent = try start(store, at: Self.noon.addingTimeInterval(1))  // never inserted, excluded
        try store.recordCapture(silent, CaptureRecord(audioMs: 3_000))
        #expect(try store.stats(now: Self.noon, timeZone: Self.utc).recentWPM == 0)

        // 100 recent dictations at 60 wpm (1 word per second), plus an older fast one that falls outside the window.
        try dictate(store, at: Self.noon.addingTimeInterval(-10_000), words: 1_000, audioMs: 1_000)
        for i in 0..<100 {
            try dictate(store, at: Self.noon.addingTimeInterval(Double(10 + i)), words: 2, audioMs: 2_000)
        }
        #expect(try store.stats(now: Self.noon, timeZone: Self.utc).recentWPM == 60)
    }

    @Test func streaksComeFromLocalDaysWithWords() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        for back in [0.0, 1, 2, 5, 6, 7, 8] {
            try dictate(store, at: Self.noon.addingTimeInterval(-back * 86_400), words: 3, audioMs: 1_000)
        }
        // A day with only a cancelled attempt does not count.
        let cancelled = try start(store, at: Self.noon.addingTimeInterval(-3 * 86_400))
        try store.finish(cancelled, status: .cancelled)

        let stats = try store.stats(now: Self.noon, timeZone: Self.utc)
        #expect(stats.currentStreakDays == 3)
        #expect(stats.longestStreakDays == 4)
    }

    @Test func secureTakesDoNotCountTowardStreaks() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try dictate(store, at: Self.noon, words: 3, audioMs: 1_000)
        // Yesterday only has a secure take, so it breaks the streak the way it does on the Stats page.
        let secure = try start(store, at: Self.noon.addingTimeInterval(-86_400))
        try store.recordInsertion(secure, InsertionRecord(finalText: "a b c", target: DictationTarget(isSecure: true)))
        try dictate(store, at: Self.noon.addingTimeInterval(-2 * 86_400), words: 3, audioMs: 1_000)
        let stats = try store.stats(now: Self.noon, timeZone: Self.utc)
        #expect(stats.currentStreakDays == 1)
        #expect(stats.longestStreakDays == 1)
    }

    @Test func streakQueryUsesTheCoveringStatsIndex() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pool = try DatabasePool(path: dir.appendingPathComponent("nested/mouthtype.sqlite").path)
        let plan = try pool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    EXPLAIN QUERY PLAN SELECT DISTINCT local_day FROM dictation
                    WHERE words_final > 0 AND COALESCE(is_secure, 0) = 0 ORDER BY local_day
                    """
            ).map { $0["detail"] as String }.joined(separator: " ")
        }
        #expect(plan.contains("dictation_stats"))
        _ = store
    }

    @Test func achievementScansReadTheCoveringStatsIndex() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pool = try DatabasePool(path: dir.appendingPathComponent("nested/mouthtype.sqlite").path)
        let queries = [
            TranscriptStore.achievementAppsSQL, TranscriptStore.achievementHandsFreeSQL, TranscriptStore.achievementNightOwlSQL,
            TranscriptStore.achievementLongestSQL, TranscriptStore.achievementWPMSQL,
        ]
        for sql in queries {
            let plan = try pool.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql).map { $0["detail"] as String }.joined(separator: " ")
            }
            #expect(plan.contains("COVERING INDEX dictation_stats"), "\(plan)")
        }
        _ = store
    }

    @Test func recentTakesReturnsTheSlimColumnsAndTheFullRowStaysAvailable() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try store.begin(DictationStart(startedAt: Self.noon, target: DictationTarget(appName: "Notes")))
        try store.recordInsertion(id, InsertionRecord(finalText: "hello there"))
        let take = try #require(try store.recentTakes(limit: 1).first)
        #expect(take.id == id && take.finalText == "hello there" && take.appName == "Notes" && take.startedAt == Self.noon.timeIntervalSince1970)
        #expect(try store.dictation(id: id)?.finalText == "hello there")
    }

    @Test func recentTakesCarryTheTakeLanguage() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let de = try store.begin(DictationStart(startedAt: Self.noon))
        try store.recordTranscription(
            de, TranscriptionRecord(transcription: Transcription(text: "hallo", processingSeconds: 0.1, engineID: "e"), rawText: "hallo", language: "de"))
        try store.recordInsertion(de, InsertionRecord(finalText: "Hallo"))
        let old = try store.begin(DictationStart(startedAt: Self.noon.addingTimeInterval(1)))
        try store.recordInsertion(old, InsertionRecord(finalText: "hello"))
        let takes = try store.recentTakes(limit: 2)
        #expect(takes.first { $0.id == de }?.language == "de")
        #expect(takes.first { $0.id == old }?.language == nil)
    }

    @Test func transcriptionRecordsSpeechOnsetAndInsertionRecordsTheDeliveryTarget() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try store.begin(
            DictationStart(
                startedAt: Self.noon, timeZone: Self.utc, target: DictationTarget(bundleID: "com.apple.Notes", appName: "Notes")
            ))
        try store.recordTranscription(
            id,
            TranscriptionRecord(
                transcription: Transcription(text: "hi", processingSeconds: 0.1, engineID: "e"), rawText: "hi", speechOnsetMs: 420
            ))
        #expect(try store.dictation(id: id)?.speechOnsetMs == 420)

        try store.recordInsertion(id, InsertionRecord(finalText: "hi", target: DictationTarget(bundleID: "com.apple.mail", appName: "Mail", isSecure: false)))
        let row = try #require(try store.dictation(id: id))
        #expect(row.appBundleId == "com.apple.mail" && row.appName == "Mail" && row.isSecure == false)

        try store.recordInsertion(id, InsertionRecord(finalText: "hi"))
        #expect(try store.dictation(id: id)?.appBundleId == "com.apple.mail")
    }

    @Test func aStaleStartedRowFromACrashDoesNotAffectRecentStatsOrTheNextDictation() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stale = try start(store, at: Self.noon.addingTimeInterval(-60))
        #expect(try store.recent(limit: 10).isEmpty)
        #expect(
            try store.stats(now: Self.noon, timeZone: Self.utc)
                == StatsSummary(
                    wordsToday: 0, recentWPM: 0, currentStreakDays: 0, longestStreakDays: 0
                ))

        let next = try dictate(store, at: Self.noon, words: 3, audioMs: 3_000)
        #expect(try store.recent(limit: 10).map(\.id) == [next])
        #expect(try store.stats(now: Self.noon, timeZone: Self.utc).wordsToday == 3)
        #expect(try store.dictation(id: stale)?.status == .started)
    }

    /// One inserted take with the given stage times (ms from key-down), written straight to the row.
    @discardableResult
    private func timedTake(
        _ store: TranscriptStore, offset: Double, asr: Int?, cleanup: Int?, asrDone: Int?, cleanupDone: Int?, keyUp: Int?, insertDone: Int?,
        secure: Bool = false, status: DictationStatus = .inserted
    ) throws -> String {
        let id = try store.begin(DictationStart(startedAt: Self.noon.addingTimeInterval(offset)))
        try store.recordInsertion(id, InsertionRecord(finalText: "hello world", target: secure ? DictationTarget(isSecure: true) : nil))
        try store.pool.write { db in
            try db.execute(
                sql: """
                    UPDATE dictation SET status = ?, asr_ms = ?, cleanup_ms = ?, asr_done_ms = ?, cleanup_done_ms = ?,
                        key_up_ms = ?, insert_done_ms = ? WHERE id = ?
                    """, arguments: [status, asr, cleanup, asrDone, cleanupDone, keyUp, insertDone, id])
        }
        return id
    }

    @Test func latencySummaryReportsMediansPerStage() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Skewed on purpose: every mean differs from its median.
        let speech = [100, 110, 120, 400, 900]
        let cleanup = [10, 20, 30, 40, 500]
        let insert = [5, 10, 15, 200, 300]
        for n in 0..<5 {
            // keyUp 1000, asr done after speech, cleanup done after cleanup, insert done after insertion.
            let asrDone = 1000 + speech[n]
            let cleanupDone = asrDone + cleanup[n]
            try timedTake(
                store, offset: Double(n), asr: speech[n], cleanup: cleanup[n], asrDone: asrDone, cleanupDone: cleanupDone,
                keyUp: 1000, insertDone: cleanupDone + insert[n])
        }
        let summary = try #require(try store.latencySummary())
        #expect(summary.takes == 5)
        #expect(summary.speechMs == 120)
        #expect(summary.cleanupMs == 30)
        #expect(summary.insertMs == 15)
        #expect(summary.keyUpToInsertedMs == 165)
    }

    @Test func latencySummaryLeavesOutTakesThatDidNotLand() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        for n in 0..<4 {
            try timedTake(store, offset: Double(n), asr: 100, cleanup: 50, asrDone: 1100, cleanupDone: 1150, keyUp: 1000, insertDone: 1200)
        }
        let id = try timedTake(store, offset: 10, asr: 100, cleanup: 50, asrDone: 1100, cleanupDone: 1150, keyUp: 1000, insertDone: 1200)
        try store.recordInsertVerdict(id, outcome: "not landed")
        #expect(try store.latencySummary() == nil)
    }

    @Test func latencySummaryNeedsACleanupFinishTimeToMeasureInsertion() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Written the way the pipeline writes them: cleanup done recorded on one take, missing on the others.
        for n in 0..<5 {
            let id = try store.begin(DictationStart(startedAt: Self.noon.addingTimeInterval(Double(n))))
            let cleanup = CleanupRecord(ms: 480, outcome: "ok", doneMs: n == 0 ? 1580 : nil)
            try store.recordInsertion(id, InsertionRecord(finalText: "hello world", cleanup: cleanup, insertDoneMs: 1610))
            try store.pool.write { db in
                try db.execute(sql: "UPDATE dictation SET asr_ms = 100, asr_done_ms = 1100, key_up_ms = 1000 WHERE id = ?", arguments: [id])
            }
        }
        let summary = try #require(try store.latencySummary())
        #expect(summary.cleanupMs == 480)
        #expect(summary.insertMs == 30)
        // Only the one take with a finish time counts; drop it and nothing is left.
        try store.pool.write { db in try db.execute(sql: "UPDATE dictation SET cleanup_done_ms = NULL") }
        #expect(try store.latencySummary()?.insertMs == nil)
    }

    @Test func latencySummaryNeedsFiveCompletedTakes() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        for n in 0..<4 {
            try timedTake(store, offset: Double(n), asr: 100, cleanup: 50, asrDone: 1100, cleanupDone: 1150, keyUp: 1000, insertDone: 1200)
        }
        #expect(try store.latencySummary() == nil)
        try timedTake(store, offset: 10, asr: 100, cleanup: 50, asrDone: 1100, cleanupDone: 1150, keyUp: 1000, insertDone: 1200)
        #expect(try store.latencySummary()?.takes == 5)
    }

    @Test func latencySummaryLeavesOutFailedAndSecureTakes() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        for n in 0..<5 {
            try timedTake(store, offset: Double(n), asr: 100, cleanup: 50, asrDone: 1100, cleanupDone: 1150, keyUp: 1000, insertDone: 1200)
        }
        try timedTake(
            store, offset: 20, asr: 9_000, cleanup: 9_000, asrDone: 19_000, cleanupDone: 29_000, keyUp: 1000, insertDone: 39_000, status: .failed)
        try timedTake(
            store, offset: 21, asr: 9_000, cleanup: 9_000, asrDone: 19_000, cleanupDone: 29_000, keyUp: 1000, insertDone: 39_000, secure: true)
        let summary = try #require(try store.latencySummary())
        #expect(summary.takes == 5)
        #expect(summary.speechMs == 100 && summary.cleanupMs == 50 && summary.insertMs == 50 && summary.keyUpToInsertedMs == 200)
    }

    @Test func latencySummaryUsesSpeechEndWhenCleanupWasSkipped() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        for n in 0..<5 {
            try timedTake(store, offset: Double(n), asr: 100, cleanup: nil, asrDone: 1100, cleanupDone: nil, keyUp: 1000, insertDone: 1130)
        }
        let summary = try #require(try store.latencySummary())
        #expect(summary.cleanupMs == nil)
        #expect(summary.insertMs == 30)
    }

    @Test func latencySummaryOnlyLooksAtTheNewestTakes() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        for n in 0..<5 {
            try timedTake(store, offset: Double(n), asr: 5_000, cleanup: nil, asrDone: 6_000, cleanupDone: nil, keyUp: 1000, insertDone: 6_100)
        }
        for n in 0..<5 {
            try timedTake(store, offset: Double(100 + n), asr: 100, cleanup: nil, asrDone: 1_100, cleanupDone: nil, keyUp: 1000, insertDone: 1_150)
        }
        #expect(try store.latencySummary(lastN: 5)?.speechMs == 100)
    }

    // MARK: Clear history

    /// Three finished takes over two days with edits, an accepted correction, saved audio, and a cancelled, failed and secure row.
    private func filledHistory(_ store: TranscriptStore, archive: AudioArchive) throws -> [String] {
        try FileManager.default.createDirectory(at: archive.directory, withIntermediateDirectories: true)
        var ids: [String] = []
        for (n, day) in [0.0, 0, 1].enumerated() {
            let id = try start(store, at: Self.noon.addingTimeInterval(-day * 86_400 + Double(n)))
            let wav = try archive.write(samples: [0.1, 0.2], id: id)
            try store.recordCapture(id, CaptureRecord(audioMs: 2_000, voicedMs: 1_500, audioPath: wav.url.path, audioExpiresAt: Self.noon))
            try store.recordTranscription(
                id,
                TranscriptionRecord(
                    transcription: Transcription(text: "heard words number \(n)", processingSeconds: 0.1, engineID: "e"),
                    rawText: "heard words number \(n)"))
            try store.recordInsertion(
                id,
                InsertionRecord(
                    finalText: "Final words number \(n) here", target: DictationTarget(appName: "Notes", windowTitle: "Secret plans")))
            ids.append(id)
        }
        try store.appendEdits(ids[0], [EditOp(stage: "snippet", kind: .replace, fromText: "sig", toText: "Best, Scott", wordDelta: 1)])
        let offer = try store.recordCorrectionOffer(dictationID: ids[0], heard: "scot", corrected: "Scott")
        try store.recordCorrectionOutcome(offer, accepted: true)
        let cancelled = try start(store)
        try store.finish(cancelled, status: .cancelled)
        let failed = try start(store)
        let failedWav = try archive.write(samples: [0.3], id: failed)
        try store.recordCapture(failed, CaptureRecord(audioPath: failedWav.url.path))
        try store.finish(failed, status: .failed, errorMessage: "engine not ready")
        let secure = try start(store)
        try store.finishSecureTake(secure, InsertionRecord(finalText: "", target: DictationTarget(isSecure: true)))
        return ids
    }

    @Test func clearHistoryRemovesTextAndAudioButKeepsStatsStreaksAndTrophyInputs() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = AudioArchive(supportDirectory: dir)
        let ids = try filledHistory(store, archive: archive)
        let statsBefore = try store.stats(now: Self.noon, timeZone: Self.utc)
        let extrasBefore = try store.achievementExtras()
        #expect(statsBefore.wordsToday > 0)
        #expect(try store.recentTakes(limit: 10).count == 3)

        try store.clearHistory(archive: archive)

        #expect(try store.recentTakes(limit: 10).isEmpty)
        #expect(try store.recentTakes(limit: 10, query: "words").isEmpty)
        #expect(try store.lastTranscript() == nil)
        #expect(try store.stats(now: Self.noon, timeZone: Self.utc) == statsBefore)
        #expect(try store.achievementExtras() == extrasBefore)
        #expect(try store.audioPaths().isEmpty)
        let leftover = try FileManager.default.contentsOfDirectory(at: archive.directory, includingPropertiesForKeys: nil)
        #expect(leftover.filter { $0.pathExtension == "wav" }.isEmpty)
        for id in ids {
            let row = try #require(try store.dictation(id: id))
            #expect(row.rawText == nil && row.finalText == nil && row.windowTitle == nil)
            #expect((row.wordsFinal ?? 0) > 0)
        }
        let edits = try store.editOps(id: ids[0])
        #expect(edits.map(\.stage) == ["snippet"] && edits.allSatisfy { $0.fromText == nil && $0.toText == nil })
        let offers = try store.corrections(dictationID: ids[0])
        #expect(offers.count == 1 && offers[0].accepted == true && offers[0].heard.isEmpty && offers[0].corrected.isEmpty)
    }

    @Test func dictationIDsAmongReturnsOnlyTheRowsThatExistAcrossChunks() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ids = try (0..<3).map { _ in try start(store) }
        let strangers = (0..<1_100).map { "no-row-\($0)" }
        #expect(try store.dictationIDs(among: strangers + ids) == Set(ids))
        #expect(try store.dictationIDs(among: []).isEmpty)
        #expect(try store.dictationIDs(among: strangers).isEmpty)
    }

    @Test func savedTextLookupAcrossChunksOmitsExpiredMissingAndUnrequestedRows() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = try start(store, at: Self.noon.addingTimeInterval(-60))
        let first = try start(store), last = try start(store), unrequested = try start(store), noText = try start(store)
        for id in [old, first, last, unrequested] {
            try store.recordTranscription(
                id, TranscriptionRecord(transcription: Transcription(text: "words", processingSeconds: 0.1, engineID: "test"), rawText: "words"))
            try store.finish(id, status: .failed)
        }
        try store.pruneText(olderThan: Self.noon.addingTimeInterval(-30))
        let missing = (0..<1_100).map { "no-row-\($0)" }
        #expect(try store.dictationIDsWithRawText(among: [first, old, noText] + missing + [last, first]) == [first, last])
        #expect(try store.dictationIDsWithRawText(among: []).isEmpty)
    }

    @Test func clearHistoryDropsRowsThatCountTowardNothing() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = AudioArchive(supportDirectory: dir)
        let ids = try filledHistory(store, archive: archive)
        try store.clearHistory(archive: archive)
        // Only the three finished takes remain: the cancelled, failed and secure rows are gone.
        #expect(try store.dictationIDs() == Set(ids))
    }

    @Test func clearHistoryKeepsAnEmptyTakeThatEarnedASnippetTrophyInput() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = AudioArchive(supportDirectory: dir)
        let empty = try start(store)
        try store.appendEdits(empty, [EditOp(stage: "snippet", kind: .replace, fromText: "sig", toText: "", wordDelta: 0)])
        try store.finish(empty, status: .empty)
        let extrasBefore = try store.achievementExtras()
        #expect(extrasBefore.snippetCount == 1)

        try store.clearHistory(archive: archive)

        #expect(try store.achievementExtras() == extrasBefore)
        #expect(try store.recentTakes(limit: 10).isEmpty)
        let edits = try store.editOps(id: empty)
        #expect(edits.map(\.stage) == ["snippet"] && edits.allSatisfy { $0.fromText == nil && $0.toText == nil })
    }

    @Test func clearHistoryThrowsWhenTheArchiveDirectoryCantBeListed() throws {
        let (store, dir) = try makeStore()
        let audioDirectory = dir.appendingPathComponent("audio")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: audioDirectory.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let archive = AudioArchive(supportDirectory: dir)
        try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
        try Data([0]).write(to: audioDirectory.appendingPathComponent("orphan.wav"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: audioDirectory.path)
        #expect(throws: (any Error).self) { try store.clearHistory(archive: archive) }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: audioDirectory.path)
        #expect(FileManager.default.fileExists(atPath: audioDirectory.appendingPathComponent("orphan.wav").path))
    }

    @Test func exportIncludesATakeInterruptedBeforeItsFinalTextAndGroupsEachDayOnce() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try start(store)
        try store.recordTranscription(
            id,
            TranscriptionRecord(
                transcription: Transcription(text: "heard only", processingSeconds: 0.1, engineID: "e"), rawText: "heard only"))
        try store.finish(id, status: .failed, errorMessage: "interrupted")
        let takes = try store.exportableTakes()
        #expect(takes.map(\.rawText) == ["heard only"] && takes.map(\.finalText) == [""])
        let markdown = HistoryExport.markdown(takes)
        #expect(markdown.contains("Before cleanup:\n\n```\nheard only\n```"))
        #expect(!markdown.contains("```\n\n```"))

        func take(_ id: String, at seconds: Double, offset: Int, day: String) -> ExportedTake {
            ExportedTake(
                id: id, startedAt: Date(timeIntervalSince1970: seconds), utcOffsetSeconds: offset, localDay: day, finalText: id)
        }
        // Timestamp order interleaves two days (the zone changed between takes); each day still gets one heading.
        let mixed = HistoryExport.markdown([
            take("c", at: 3_000, offset: 0, day: "2026-10-13"), take("b", at: 2_000, offset: -3_600, day: "2026-10-12"),
            take("a", at: 1_000, offset: 0, day: "2026-10-13"),
        ])
        #expect(mixed.components(separatedBy: "## 2026-10-13").count == 2)
        #expect(mixed.range(of: "## 2026-10-13")!.lowerBound < mixed.range(of: "## 2026-10-12")!.lowerBound)
    }

    @Test func exportFencesTextLongerThanAnyBacktickRunItHolds() {
        let take = ExportedTake(
            id: "x", startedAt: Date(timeIntervalSince1970: 0), utcOffsetSeconds: 0, localDay: "1970-01-01",
            finalText: "```swift\nlet a = 1\n````\n## Not a heading")
        let markdown = HistoryExport.markdown([take])
        #expect(markdown.contains("`````\n```swift\nlet a = 1\n````\n## Not a heading\n`````"))
    }

    @Test func clearHistoryKeepsEveryRowWhenAnAudioFileCantBeRemoved() throws {
        let (store, dir) = try makeStore()
        let audioDirectory = dir.appendingPathComponent("audio")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: audioDirectory.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let archive = AudioArchive(supportDirectory: dir)
        let ids = try filledHistory(store, archive: archive)
        // A read-only directory refuses removal.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: audioDirectory.path)
        #expect(throws: (any Error).self) { try store.clearHistory(archive: archive) }
        #expect(try store.recentTakes(limit: 10).count == ids.count)
    }

    // MARK: Text retention

    @Test func textRetentionAgesCutOffFromNowAndForeverNeverDoes() {
        let now = Self.noon
        #expect(TextRetentionAge.forever.cutoff(at: now) == nil)
        #expect(TextRetentionAge.day1.cutoff(at: now) == now.addingTimeInterval(-86_400))
        #expect(TextRetentionAge.days7.cutoff(at: now) == now.addingTimeInterval(-7 * 86_400))
        #expect(TextRetentionAge.days30.cutoff(at: now) == now.addingTimeInterval(-30 * 86_400))
        #expect(TextRetentionAge.days90.cutoff(at: now) == now.addingTimeInterval(-90 * 86_400))
        #expect(TextRetentionAge.days365.cutoff(at: now) == now.addingTimeInterval(-365 * 86_400))
    }

    @Test func pruningTextClearsOnlyOlderTakesAndTheyKeepCountingInStats() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = AudioArchive(supportDirectory: dir)
        let ids = try filledHistory(store, archive: archive)
        let statsBefore = try store.stats(now: Self.noon, timeZone: Self.utc)
        let extrasBefore = try store.achievementExtras()
        let audioBefore = try store.audioPaths().count

        // Half a day back: only the take from the day before is older.
        let pruned = try store.pruneText(olderThan: Self.noon.addingTimeInterval(-43_200))
        #expect(pruned == 1)
        let old = try #require(try store.dictation(id: ids[2]))
        #expect(old.rawText == nil && old.finalText == nil && old.detText == nil && old.wordTimingsJson == nil)
        #expect(old.windowTitle == nil && old.appName == "Notes" && (old.wordsFinal ?? 0) > 0 && old.status == .inserted)
        for id in ids.prefix(2) {
            let kept = try #require(try store.dictation(id: id))
            #expect(kept.finalText != nil && kept.rawText != nil && kept.windowTitle == "Secret plans")
        }
        #expect(try store.recentTakes(limit: 10).count == 2)
        #expect(try store.recentTakes(limit: 10, query: "number").count == 2)
        // The edits and the accepted correction belong to a newer take and stay readable.
        #expect(try store.editOps(id: ids[0]).first?.toText == "Best, Scott")
        #expect(try store.corrections(dictationID: ids[0]).first?.corrected == "Scott")
        // Counts, streaks, trophy inputs and the audio are untouched.
        #expect(try store.stats(now: Self.noon, timeZone: Self.utc) == statsBefore)
        #expect(try store.achievementExtras() == extrasBefore)
        #expect(try store.audioPaths().count == audioBefore)

        // Repeating the prune finds nothing more to do.
        #expect(try store.pruneText(olderThan: Self.noon.addingTimeInterval(-43_200)) == 0)
    }

    @Test func pruningTextBlanksEditsAndCorrectionsOfTheOlderTakes() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = AudioArchive(supportDirectory: dir)
        let ids = try filledHistory(store, archive: archive)
        let extrasBefore = try store.achievementExtras()
        // Everything is older than an hour from now.
        #expect(try store.pruneText(olderThan: Self.noon.addingTimeInterval(3_600)) == 3)
        #expect(try store.recentTakes(limit: 10).isEmpty)
        #expect(try store.recentTakes(limit: 10, query: "words").isEmpty)
        let edits = try store.editOps(id: ids[0])
        #expect(edits.map(\.stage) == ["snippet"] && edits.allSatisfy { $0.fromText == nil && $0.toText == nil })
        let offers = try store.corrections(dictationID: ids[0])
        #expect(offers.count == 1 && offers[0].accepted == true && offers[0].heard.isEmpty && offers[0].corrected.isEmpty)
        #expect(try store.achievementExtras() == extrasBefore)
        #expect(try store.pruneText(olderThan: Self.noon.addingTimeInterval(3_600)) == 0)
    }

    @Test func aPrunedTakeWhoseAudioIsKeptStaysListedAsAudioOnlyButNeverMatchesASearch() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = AudioArchive(supportDirectory: dir)
        let ids = try filledHistory(store, archive: archive)
        #expect(try store.pruneText(olderThan: Self.noon.addingTimeInterval(3_600)) == 3)

        // The menu and suggestions never see a take with no text.
        #expect(try store.recentTakes(limit: 10).isEmpty)
        // Home keeps the three completed takes for their audio; the failed, cancelled and secure rows are not among them.
        let audioOnly = try store.recentTakes(limit: 10, includingAudioOnly: true)
        #expect(Set(audioOnly.map(\.id)) == Set(ids))
        #expect(audioOnly.allSatisfy { $0.audioPath != nil && $0.finalText == nil && $0.rawText == nil })
        #expect(try store.recentTakes(limit: 2, includingAudioOnly: true).count == 2)
        // Searching only matches rows that still have text.
        #expect(try store.recentTakes(limit: 10, query: "words", includingAudioOnly: true).isEmpty)

        // Once the audio is purged the row has nothing left to show.
        try store.clearAudio(ids: ids)
        #expect(try store.recentTakes(limit: 10, includingAudioOnly: true).isEmpty)
    }

    @Test func pruningTextOnAnEmptyStoreDoesNothing() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try store.pruneText(olderThan: Self.noon) == 0)
    }

    // MARK: Paused takes

    private func recordedTake(_ store: TranscriptStore, at date: Date, keepsText: Bool) throws -> String {
        let id = try store.begin(
            DictationStart(
                startedAt: date, timeZone: Self.utc,
                target: DictationTarget(appName: "Notes", urlDomain: keepsText ? "example.com" : nil, windowTitle: keepsText ? "Secret plans" : nil)))
        try store.recordCapture(id, CaptureRecord(audioMs: 4_000, voicedMs: 3_000))
        try store.recordTranscription(
            id,
            TranscriptionRecord(
                transcription: Transcription(
                    text: "um hello there friend", words: [WordTiming(word: "hello", start: 0.1, end: 0.4, confidence: 0.9)],
                    processingSeconds: 0.1, engineID: "e"),
                rawText: "um hello there friend", boostTerms: ["Scott"], keepsText: keepsText))
        try store.recordInsertion(
            id, InsertionRecord(finalText: "Hello there, friend.", detText: "Hello there, friend.", keepsText: keepsText))
        try store.appendEdits(
            id,
            [
                EditOp(stage: "filler", kind: .delete, fromText: keepsText ? "um" : nil, wordDelta: -1),
                EditOp(stage: "snippet", kind: .replace, fromText: keepsText ? "sig" : nil, toText: keepsText ? "Best, Scott" : nil, wordDelta: 1),
            ])
        return id
    }

    @Test func aPausedTakeLeavesATextFreeStubThatStatsStillCount() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (twinStore, twinDir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: twinDir) }
        let id = try recordedTake(store, at: Self.noon, keepsText: false)
        _ = try recordedTake(twinStore, at: Self.noon, keepsText: true)

        let row = try #require(try store.dictation(id: id))
        #expect(row.rawText == nil && row.detText == nil && row.finalText == nil)
        #expect(row.wordTimingsJson == nil && row.boostTermsAppliedJson == nil && row.windowTitle == nil && row.urlDomain == nil)
        #expect(row.audioPath == nil && row.appName == "Notes" && row.status == .inserted)
        #expect(row.wordsFinal == 3 && row.wordsRaw == 4 && row.charsFinal == 20 && row.isSecure != true)
        #expect(try store.recentTakes(limit: 10).isEmpty)
        #expect(try store.recentTakes(limit: 10, query: "hello").isEmpty)
        #expect(try store.lastTranscript() == nil)
        #expect(try store.exportableTakes().isEmpty)
        let edits = try store.editOps(id: id)
        #expect(edits.map(\.stage) == ["filler", "snippet"] && edits.allSatisfy { $0.fromText == nil && $0.toText == nil })
        #expect(edits.map(\.wordDelta) == [-1, 1])

        // The take counts exactly as the same take with its text kept.
        #expect(
            try store.stats(now: Self.noon, timeZone: Self.utc) == twinStore.stats(now: Self.noon, timeZone: Self.utc))
        #expect(try store.stats(now: Self.noon, timeZone: Self.utc).wordsToday == 3)
        #expect(try store.achievementExtras() == twinStore.achievementExtras())
    }

    @Test func clearHistoryWorksOnAnEmptyStore() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try store.clearHistory(archive: AudioArchive(supportDirectory: dir))
        #expect(try store.dictationIDs().isEmpty)
    }
}
