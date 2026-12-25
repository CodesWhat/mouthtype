import Foundation
import GRDB
import Synchronization
import Testing

@testable import MouthtypeCore

@Suite struct HistoryImportStoreTests {
    /// 2026-10-10 12:00 UTC.
    private let now = Date(timeIntervalSince1970: 1_791_633_600)
    private let utc = TimeZone(identifier: "UTC")!

    private func withDirectory<T>(_ body: (URL) throws -> T) throws -> T {
        let directory = try SavedData.newTemporaryDirectory("history-import")
        defer { try? FileManager.default.removeItem(at: directory) }
        return try body(directory)
    }

    private func store(in directory: URL, name: String = "mouthtype.sqlite") throws -> TranscriptStore {
        try TranscriptStore(url: directory.appendingPathComponent(name))
    }

    private func take(_ text: String, ago: TimeInterval, raw: String? = nil, app: String? = "Notes") -> ImportedTake {
        ImportedTake(source: .voiceInk, startedAt: now.addingTimeInterval(-ago), text: text, rawText: raw, appName: app)
    }

    private func count(_ store: TranscriptStore, _ sql: String = "SELECT COUNT(*) FROM dictation") throws -> Int {
        try store.pool.read { try Int.fetchOne($0, sql: sql) ?? 0 }
    }

    /// Takes of every kind the totals read, with fixed ids so two stores seeded this way are alike.
    private func seed(_ store: TranscriptStore, archive: AudioArchive) throws {
        let text = String(repeating: "alpha bravo charlie delta ", count: 8)
        for index in 0..<8 {
            let id = "native-\(index)"
            try store.begin(
                DictationStart(
                    id: id, startedAt: now.addingTimeInterval(-Double(index) * 30_000 - 600), timeZone: utc,
                    mode: index.isMultiple(of: 2) ? .handsFree : .hold,
                    target: DictationTarget(appName: ["Mail", "Notes", "Editor", "Chat"][index % 4])))
            let url = try archive.write(samples: [Float](repeating: 0.1, count: 16_000), id: id).url
            try store.recordCapture(id, CaptureRecord(keyUpMs: 9_000, audioMs: 9_000, voicedMs: 8_000, audioPath: url.path))
            try store.recordInsertion(id, InsertionRecord(finalText: text, outcome: "confirmed", insertDoneMs: 9_500))
        }
        try store.appendEdits("native-0", [EditOp(stage: "snippet", kind: .replace, fromText: "a", toText: "b")])
        let correction = try store.recordCorrectionOffer(dictationID: "native-1", heard: "alfa", corrected: "alpha")
        try store.recordCorrectionOutcome(correction, accepted: true)

        try store.begin(DictationStart(id: "failed", startedAt: now.addingTimeInterval(-5_000), timeZone: utc))
        let failed = try archive.write(samples: [Float](repeating: 0.1, count: 16_000), id: "failed").url
        try store.recordCapture("failed", CaptureRecord(audioMs: 1_000, audioPath: failed.path))
        try store.finish("failed", status: .failed, errorMessage: "no")

        try store.begin(DictationStart(id: "crashed", startedAt: now.addingTimeInterval(-300), timeZone: utc))
        let crashed = try archive.write(samples: [Float](repeating: 0.1, count: 16_000), id: "crashed").url
        try store.recordCapture("crashed", CaptureRecord(audioMs: 1_000, audioPath: crashed.path))

        try store.begin(
            DictationStart(id: "secure", startedAt: now.addingTimeInterval(-400), timeZone: utc, target: DictationTarget(isSecure: true)))
        try store.finishSecure("secure", status: .cancelled)
    }

    /// Imported takes on the same days and apps as the seeded ones, many newer than any of them.
    private var mixedTakes: [ImportedTake] {
        (0..<60).map { index in
            take(
                String(repeating: "echo foxtrot golf hotel ", count: 30) + "\(index)", ago: Double(index) * 90_000 + 1,
                raw: "echo", app: ["Mail", "Another", "Third", "Fourth"][index % 4])
        } + [take("newest of all", ago: 0, app: nil)]
    }

    private struct Totals: Equatable {
        var stats: StatsSummary
        var snapshot: StatsSnapshot
        var samples: [DictationSample]
        var extras: AchievementExtras
        var statuses: [AchievementStatus]
        var latency: LatencySummary?
        var lastTake: LastTranscriptTake?
        var latestEnded: Date?
        var unfinished: [String]
        var saved: [String]
        var recoveryAudio: Set<String>
        var retentionCandidates: Set<String>
        var audio: [String]
        var secure: [String]
    }

    private func totals(_ store: TranscriptStore) throws -> Totals {
        let snapshot = try store.statsSnapshot(now: now, timeZone: utc)
        let extras = try store.achievementExtras(calibrated: false)
        return Totals(
            stats: try store.stats(now: now, timeZone: utc), snapshot: snapshot, samples: try store.statsSamples(), extras: extras,
            statuses: AchievementEngine.evaluate(AchievementInput(snapshot: snapshot, extras: extras)),
            latency: try store.latencySummary(), lastTake: try store.lastTranscriptTake(),
            latestEnded: try store.latestTerminalStartedAt(),
            unfinished: try store.unfinished(from: .distantPast, before: now).map(\.id),
            saved: try store.savedRecordingCandidates(from: .distantPast, before: now).map(\.id),
            recoveryAudio: try store.recoveryAudioIDs(), retentionCandidates: try store.audioRetentionCandidateIDs(),
            audio: try store.audioPaths().map(\.id).sorted(), secure: try store.secureTakes().map(\.id))
    }

    @Test func anImportLeavesEveryTotalAsItWas() throws {
        try withDirectory { directory in
            let store = try store(in: directory)
            let archive = AudioArchive(supportDirectory: directory)
            try seed(store, archive: archive)
            let before = try totals(store)
            #expect(before.stats.wordsToday > 0 && before.lastTake != nil && before.latency != nil)

            #expect(try store.importHistory(mixedTakes, source: .voiceInk, timeZone: utc) == mixedTakes.count)

            #expect(try totals(store) == before)
            #expect(try store.lastTranscript()?.hasPrefix("alpha") == true)
            #expect(try store.pool.read { try TranscriptStore.fetchLifetimeSignature($0) }.count == 8)
        }
    }

    /// Recovery and retention change what they read, so two stores alike apart from the import are compared.
    @Test func recoveryAndRetentionDoTheSameAfterAnImport() throws {
        try withDirectory { directory in
            var results: [(RecoveryScan, [String], [String])] = []
            for imports in [false, true] {
                let root = directory.appendingPathComponent(imports ? "with" : "without")
                let store = try store(in: root)
                let archive = AudioArchive(supportDirectory: root)
                try seed(store, archive: archive)
                if imports { try store.importHistory(mixedTakes, source: .voiceInk, timeZone: utc) }
                let scan = try DictationRecovery.scan(store: store, archive: archive, now: now, launchedAt: now)
                // Retention goes by the files' own dates, so it runs forty days after they were really written.
                let removed = try AudioRetentionMaintenance.prune(
                    archive: archive, store: store, policy: AudioRetentionPolicy(age: .day1), now: Date().addingTimeInterval(40 * 86_400))
                let saved = try DictationRecovery.saved(store: store, archive: archive, launchedAt: now).map(\.id)
                results.append((scan, removed.sorted(), saved))
            }
            // The crashed take is still offered, though imported takes are newer.
            #expect(results[0].0.newest?.id == "crashed")
            #expect(results[1].0.newest?.id == "crashed")
            #expect(results[0].0.olderCount == results[1].0.olderCount && results[0].0.lostCount == results[1].0.lostCount)
            #expect(!results[0].1.isEmpty)
            #expect(results[0].1 == results[1].1)
            #expect(results[0].2 == results[1].2)
        }
    }

    @Test func anImportedRowHoldsTextAndNothingThatCounts() throws {
        try withDirectory { directory in
            let store = try store(in: directory)
            let imported = ImportedTake(
                source: .typeWhisper, startedAt: now.addingTimeInterval(-100), text: "Hello there.", rawText: "um hello there",
                appName: "Mail", appBundleID: "com.apple.mail")
            try store.importHistory([imported], source: .typeWhisper, timeZone: utc)

            let row = try #require(try store.dictation(id: imported.id))
            #expect(row.status == .imported)
            #expect(row.importedFrom == "typewhisper")
            #expect(row.wordsFinal == 0)
            #expect(row.finalText == "Hello there." && row.rawText == "um hello there")
            #expect(row.appName == "Mail" && row.appBundleId == "com.apple.mail")
            #expect(row.audioPath == nil && row.windowTitle == nil && row.urlDomain == nil && row.promptSha == nil)
            #expect(row.asrEngineId == nil && row.asrModelRev == nil && row.cleanerId == nil && row.isSecure == nil)
            #expect(row.startedAt == imported.startedAt.timeIntervalSince1970)
            #expect(row.localDay == "2026-10-10" && row.utcOffsetS == 0)
            #expect(throws: TranscriptStoreError.notCancelled(.imported)) { try store.reopen(imported.id) }
            #expect(try store.saveRerun(id: imported.id, original: "Hello there.", text: "x") == false)
        }
    }

    @Test func theDayAndOffsetComeFromTheZoneAtThatMoment() throws {
        try withDirectory { directory in
            let store = try store(in: directory)
            let newYork = try #require(TimeZone(identifier: "America/New_York"))
            let times = [
                "2025-01-15T04:30:00Z", "2025-07-15T04:30:00Z", "2025-03-09T06:59:00Z", "2025-03-09T07:00:00Z", "2025-11-02T03:30:00Z",
            ]
            let takes = try times.map { ImportedTake(source: .voiceInk, startedAt: try Date($0, strategy: .iso8601), text: $0) }
            try store.importHistory(takes, source: .voiceInk, timeZone: newYork)
            let rows = try takes.map { try #require(try store.dictation(id: $0.id)) }
            #expect(rows.map(\.utcOffsetS) == [-18_000, -14_400, -18_000, -14_400, -14_400])
            #expect(rows.map(\.localDay) == ["2025-01-14", "2025-07-15", "2025-03-09", "2025-03-09", "2025-11-01"])
        }
    }

    @Test func importingTwiceAddsNothingAndChangesNothing() throws {
        try withDirectory { directory in
            let store = try store(in: directory)
            let first = take("same", ago: 100, raw: "first", app: "One")
            #expect(try store.importHistory([first], source: .voiceInk) == 1)
            // The same source, time and text with other details: the saved row stays as it was.
            let again = take("same", ago: 100, raw: "second", app: "Two")
            #expect(again.id == first.id)
            #expect(try store.importHistory([again, take("new", ago: 50)], source: .voiceInk) == 1)
            #expect(try store.dictation(id: first.id)?.appName == "One")
            #expect(try store.dictation(id: first.id)?.rawText == "first")
            #expect(try count(store) == 2)
            #expect(try store.importedTakeCount() == 2)
        }
    }

    @Test func thePlanCountsWhatIsSavedAndWhatIsTooOld() throws {
        try withDirectory { directory in
            let store = try store(in: directory)
            let day = 86_400.0
            var file = HistoryImportFile(source: .voiceInk)
            file.takes = [take("saved", ago: day), take("new", ago: 2 * day), take("old", ago: 40 * day), take("newer", ago: 60)]
            (file.noText, file.badTime, file.unreadable, file.tooLong, file.repeated) = (1, 2, 3, 4, 5)
            try store.importHistory([file.takes[0]], source: .voiceInk)

            let limited = try store.planHistoryImport(file, textCutoff: TextRetentionAge.days30.cutoff(at: now))
            #expect(limited.takes.map(\.text) == ["new", "newer"])
            #expect(limited.alreadyImported == 1 && limited.tooOld == 1)
            #expect(limited.firstDate == file.takes[1].startedAt && limited.lastDate == file.takes[3].startedAt)
            #expect((limited.noText, limited.badTime, limited.unreadable, limited.tooLong, limited.repeated) == (1, 2, 3, 4, 5))

            let forever = try store.planHistoryImport(file, textCutoff: nil)
            #expect(forever.takes.map(\.text) == ["new", "old", "newer"])
            #expect(forever.tooOld == 0)
            #expect(try count(store) == 1)
        }
    }

    @Test func aFailureHalfwayLeavesNoRows() throws {
        try withDirectory { directory in
            let store = try store(in: directory)
            try store.importHistory([take("already here", ago: 1)], source: .voiceInk)
            try store.pool.write { db in
                try db.execute(
                    sql: "CREATE TRIGGER fail_halfway BEFORE INSERT ON dictation WHEN new.final_text = 'boom' BEGIN SELECT RAISE(ABORT, 'boom'); END")
            }
            let takes = (0..<20).map { take($0 == 10 ? "boom" : "zebra \($0)", ago: Double($0 + 10)) }
            #expect(throws: DatabaseError.self) { try store.importHistory(takes, source: .voiceInk) }
            #expect(try count(store) == 1)
            #expect(try store.recentTakes(limit: 50, query: "zebra").isEmpty)
        }
    }

    @Test func aCancelPartWayLeavesNoRows() throws {
        try withDirectory { directory in
            let store = try store(in: directory)
            let takes = (0..<1_200).map { take("zebra \($0)", ago: Double($0 + 10)) }
            var checks = 0
            #expect(throws: CancellationError.self) {
                try store.importHistory(takes, source: .voiceInk) {
                    checks += 1
                    return checks == 3
                }
            }
            #expect(try count(store) == 0)
            #expect(try count(store, "SELECT COUNT(*) FROM take_search") == 0)
        }
    }

    @Test func homeSearchAndExportShowImportedTakes() throws {
        try withDirectory { directory in
            let store = try store(in: directory)
            try store.importHistory([take("a zebra crossing", ago: 10, raw: "a zebra crosing")], source: .voiceInk, timeZone: utc)
            let found = try store.recentTakes(limit: 10, query: "zebra")
            #expect(found.map(\.finalText) == ["a zebra crossing"])
            #expect(found.first?.importedFrom == "voiceink")
            #expect(try store.recentTakes(limit: 10, includingAudioOnly: true).count == 1)
            #expect(try store.recentTakes(limit: 10, includingImported: false).isEmpty)
            let exported = try store.exportableTakes()
            #expect(exported.first?.importedFrom == "voiceink")
            #expect(HistoryExport.markdown(exported).contains("### 11:59 · Notes · Imported from VoiceInk\n"))
            // The scoring tools read what this engine heard, so another app's takes stay out of them.
            #expect(try TranscriptHistory.entries(at: directory.appendingPathComponent("mouthtype.sqlite")).isEmpty)
        }
    }

    @Test func removeDeletesOnlyImportedRowsAndTheirSearchEntries() throws {
        try withDirectory { directory in
            let store = try store(in: directory)
            let archive = AudioArchive(supportDirectory: directory)
            try seed(store, archive: archive)
            let ids = try store.dictationIDs()
            let before = try totals(store)
            try store.importHistory(mixedTakes, source: .voiceInk, timeZone: utc)

            #expect(try store.removeImportedHistory() == mixedTakes.count)

            #expect(try store.dictationIDs() == ids)
            #expect(try totals(store) == before)
            #expect(try store.importedTakeCount() == 0)
            #expect(try store.recentTakes(limit: 100, query: "foxtrot").isEmpty)
            #expect(try !store.recentTakes(limit: 100, query: "alpha").isEmpty)
            #expect(try store.removeImportedHistory() == 0)
        }
    }

    @Test func clearHistoryDeletesImportedRowsOutright() throws {
        try withDirectory { directory in
            let store = try store(in: directory)
            let archive = AudioArchive(supportDirectory: directory)
            try seed(store, archive: archive)
            let before = try store.statsSnapshot(now: now, timeZone: utc)
            try store.importHistory(mixedTakes, source: .voiceInk, timeZone: utc)

            try store.clearHistory(archive: archive)

            #expect(try count(store, "SELECT COUNT(*) FROM dictation WHERE imported_from IS NOT NULL") == 0)
            #expect(try count(store) == 8)
            let after = try store.statsSnapshot(now: now, timeZone: utc)
            #expect(after.report == before.report && after.records == before.records)
        }
    }

    @Test func theTextLimitDeletesOldImportedTakesAndTheirSearchEntries() throws {
        try withDirectory { directory in
            let store = try store(in: directory)
            let old = take("zebra imported", ago: 10 * 86_400)
            let fresh = take("fresh imported", ago: 60)
            try store.importHistory([old, fresh], source: .voiceInk)
            try store.begin(DictationStart(id: "mine", startedAt: now.addingTimeInterval(-10 * 86_400)))
            try store.recordInsertion("mine", InsertionRecord(finalText: "zebra of my own"))

            #expect(try store.pruneText(olderThan: now.addingTimeInterval(-86_400)) == 2)

            // Mine stays as a row for Stats; the imported one is gone.
            #expect(try store.dictation(id: "mine") != nil && store.dictation(id: "mine")?.finalText == nil)
            #expect(try store.dictation(id: old.id) == nil)
            #expect(try store.dictation(id: fresh.id)?.finalText == "fresh imported")
            #expect(try store.importedTakeCount() == 1)
            #expect(try store.recentTakes(limit: 10, query: "zebra").isEmpty)
            try store.pool.read { db in
                try #expect(SavedData.indexedRowids(db) == SavedData.eligibleRowids(db))
            }
            // Nothing is left to say it was already imported.
            let file = try HistoryImport.parse(
                Data((HistoryImportSamples.voiceInkHeader + "\n" + HistoryImportSamples.voiceInkRow("zebra imported")).utf8),
                source: .voiceInk, now: now)
            try store.importHistory(file.takes, source: .voiceInk)
            try store.pruneText(olderThan: now.addingTimeInterval(-60))
            let again = try store.planHistoryImport(file, textCutoff: nil)
            #expect(again.alreadyImported == 0 && again.takes == file.takes)
        }
    }

    private func seedOldImports(_ store: TranscriptStore, count: Int) throws {
        let takes = (0..<count).map { take("an invented take about the garden number \($0)", ago: 10 * 86_400 + Double($0)) }
        try store.importHistory(takes, source: .voiceInk)
    }

    @Test func aTakeStartedWhileTheTextLimitDeletesImportedTakesIsNotHeldUp() async throws {
        let directory = try SavedData.newTemporaryDirectory("history-prune")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try store(in: directory)
        try seedOldImports(store, count: HistoryImport.maximumTakes)
        let cutoff = now.addingTimeInterval(-86_400)
        let pruning = Task.detached { try store.pruneText(olderThan: cutoff) }
        // Waits for the first batch to land. Deleting them all at once would leave none by then.
        let deadline = ContinuousClock.now + .seconds(60)
        while try store.importedTakeCount() == HistoryImport.maximumTakes, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }

        let started = ContinuousClock.now
        try store.begin(DictationStart(id: "mine", startedAt: now))
        let waited = ContinuousClock.now - started
        let left = try store.importedTakeCount()
        print("a take's write waited \(waited) with \(left) imported takes still to delete")

        #expect(left > 0, "the write waited for the whole delete")
        #expect(try await pruning.value == HistoryImport.maximumTakes)
        #expect(try store.importedTakeCount() == 0)
        #expect(try store.dictation(id: "mine") != nil)
        try await store.pool.read { db in
            try #expect(SavedData.indexedRowids(db) == SavedData.eligibleRowids(db))
        }
    }

    /// A quit or a failure between two batches: your own text is already gone, the first batch stays deleted and the next
    /// run finishes the job.
    @Test func aPruneThatStopsBetweenBatchesIsFinishedByTheNextOne() throws {
        try withDirectory { directory in
            let url = directory.appendingPathComponent("mouthtype.sqlite")
            let count = TranscriptStore.pruneBatch * 2 + 5
            let cutoff = now.addingTimeInterval(-86_400)
            do {
                let store = try store(in: directory)
                try seedOldImports(store, count: count)
                try store.begin(DictationStart(id: "mine", startedAt: now.addingTimeInterval(-10 * 86_400)))
                try store.recordInsertion("mine", InsertionRecord(finalText: "words of my own"))
                try store.appendEdits("mine", [EditOp(stage: "snippet", kind: .replace, fromText: "a", toText: "b")])
                let correction = try store.recordCorrectionOffer(dictationID: "mine", heard: "alfa", corrected: "alpha")
                try store.recordCorrectionOutcome(correction, accepted: true)
                try store.pool.write {
                    try $0.execute(
                        sql: """
                            CREATE TRIGGER stop BEFORE DELETE ON dictation
                            WHEN (SELECT COUNT(*) FROM dictation WHERE imported_from IS NOT NULL) <= \(TranscriptStore.pruneBatch + 5)
                            BEGIN SELECT RAISE(ABORT, 'no'); END
                            """)
                }
                let told = Mutex(0)
                let observer = NotificationCenter.default.addObserver(
                    forName: TranscriptStore.achievementInputsChanged, object: store, queue: nil
                ) { _ in told.withLock { $0 += 1 } }
                defer { NotificationCenter.default.removeObserver(observer) }
                let revision = store.inputsRevision

                #expect(try store.pruneText(olderThan: cutoff) == TranscriptStore.pruneBatch + 1)

                #expect(told.withLock { $0 } == 1)
                #expect(store.inputsRevision == revision + 1)
                #expect(try store.dictation(id: "mine") != nil && store.dictation(id: "mine")?.finalText == nil)
                #expect(try self.count(store, "SELECT COUNT(*) FROM edit_op WHERE from_text IS NOT NULL OR to_text IS NOT NULL") == 0)
                #expect(try self.count(store, "SELECT COUNT(*) FROM correction WHERE heard != '' OR corrected != ''") == 0)
                #expect(try store.importedTakeCount() == TranscriptStore.pruneBatch + 5)
                // With nothing cleared, the failure is the caller's to report.
                #expect(throws: DatabaseError.self) { try store.pruneText(olderThan: cutoff) }
                try store.pool.write { try $0.execute(sql: "DROP TRIGGER stop") }
            }
            let store = try TranscriptStore(url: url)
            #expect(try store.pruneText(olderThan: cutoff) == TranscriptStore.pruneBatch + 5)
            #expect(try store.importedTakeCount() == 0)
            try store.pool.read { db in
                try #expect(SavedData.indexedRowids(db) == SavedData.eligibleRowids(db))
            }
        }
    }

    /// Imported takes are newer than the person's own, so these must not walk them to reach one.
    @Test func theLatestTakeLookupsReadTheIndexOfTakesDictatedHere() throws {
        try withDirectory { directory in
            let store = try store(in: directory)
            let queries: [(String, StatementArguments)] = [
                (TranscriptStore.lastTranscriptSQL, [DictationStatus.inserted]),
                (TranscriptStore.latencySQL, [DictationStatus.inserted, 50]),
                (TranscriptStore.latestTerminalSQL, ["inserted", "cancelled", "too_short", "empty", "failed"]),
                (TranscriptStore.recentPaceSQL, []),
            ]
            for (sql, arguments) in queries {
                let plan = try store.pool.read { db in
                    try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: arguments)
                        .map { $0["detail"] as String }.joined(separator: " | ")
                }
                #expect(plan.contains("USING INDEX dictation_dictated"), "plan: \(plan)")
                #expect(!plan.contains("USE TEMP B-TREE"), "plan: \(plan)")
            }
            let index = try store.pool.read {
                try String.fetchOne($0, sql: "SELECT sql FROM sqlite_master WHERE name = 'dictation_dictated'")
            }
            #expect(index?.hasSuffix("ON dictation(started_at) WHERE imported_from IS NULL") == true)
        }
    }

    @Test func aVersionEightDatabaseKeepsEveryRow() throws {
        try withDirectory { directory in
            let url = directory.appendingPathComponent("mouthtype.sqlite")
            try SavedData.loadFixture("schema-v0.13.1.sql", into: url)
            do {
                let queue = try DatabaseQueue(path: url.path)
                try TranscriptStore.migrator.migrate(queue, upTo: "v8-take-rerun")
                try queue.write { db in
                    try db.execute(sql: "UPDATE dictation SET rerun_text = 'again' WHERE id = '00000000-0000-0000-0000-000000000004'")
                }
                try #expect(queue.read { try TranscriptStore.migrator.appliedMigrations($0).last } == "v8-take-rerun")
                try #expect(queue.read { try $0.columns(in: "dictation").map(\.name).contains("imported_from") } == false)
            }
            let before = try SavedData.state(url)
            #expect(before.rows["dictation"] == 27)

            let store = try TranscriptStore(url: url)

            let after = try SavedData.state(url)
            #expect(after.rows == before.rows)
            #expect(after.digests == before.digests)
            try store.pool.read { db in
                try #expect(TranscriptStore.migrator.appliedMigrations(db).last == "v10-translated-takes")
                try #expect(db.columns(in: "dictation").map(\.name).contains("imported_from"))
                try #expect(db.indexes(on: "dictation").contains { $0.name == "dictation_dictated" })
                try #expect(Int.fetchOne(db, sql: "SELECT COUNT(*) FROM dictation WHERE imported_from IS NOT NULL") == 0)
                try #expect(SavedData.indexedRowids(db) == SavedData.eligibleRowids(db))
            }
        }
    }

    /// The whole path for the most takes allowed: read, plan and write.
    @Test func aHundredThousandTakesImportInTime() throws {
        try withDirectory { directory in
            let url = directory.appendingPathComponent("history.csv")
            var lines = [HistoryImportSamples.voiceInkHeader]
            let first = now.addingTimeInterval(-200_000 * 60)
            let style = Date.ISO8601FormatStyle()
            for index in 0..<HistoryImport.maximumTakes {
                lines.append(
                    HistoryImportSamples.voiceInkRow(
                        "an invented take about the garden and the weather number \(index)",
                        "\"An invented take, about the garden and the weather, number \(index).\"",
                        at: first.addingTimeInterval(Double(index) * 60).formatted(style)))
            }
            try Data(lines.joined(separator: "\n").utf8).write(to: url)
            lines = []
            let store = try store(in: directory)

            let started = ContinuousClock.now
            let file = try HistoryImport.read(url, source: .voiceInk, now: now)
            let plan = try store.planHistoryImport(file, textCutoff: nil)
            let added = try store.importHistory(plan.takes, source: .voiceInk)
            let elapsed = ContinuousClock.now - started
            print("imported \(added) takes in \(elapsed)")

            #expect(added == HistoryImport.maximumTakes)
            #expect(elapsed < TextTestSupport.budget(.seconds(30)))
            #expect(try store.importedTakeCount() == HistoryImport.maximumTakes)
        }
    }
}
