import Foundation
import GRDB
import Synchronization

enum TranscriptStoreError: Error, Equatable {
    case unknownDictation(String)
    case notTerminal(DictationStatus)
    case notCancelled(DictationStatus)
    /// The database was written by a newer Mouthtype. Opening it here would run old code against a schema it doesn't know.
    case newerSchema
}

extension TranscriptStoreError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .newerSchema:
            "History was saved by a newer version of Mouthtype. Update Mouthtype to open it; this version leaves it untouched."
        default: nil
        }
    }
}

/// Stops a `TranscriptStore.observeHistory` observation when cancelled or released.
public final class TakesObservation: @unchecked Sendable {
    private let cancellable: AnyDatabaseCancellable
    init(_ cancellable: AnyDatabaseCancellable) { self.cancellable = cancellable }
    public func cancel() { cancellable.cancel() }
}

/// What a history search found.
public struct HistoryMatches: Equatable, Sendable {
    public var takes: [TakeRecord]
    /// The words a plain question was cut down to, when the search as typed found nothing. Empty otherwise.
    public var plainWords: [String]

    public init(takes: [TakeRecord], plainWords: [String] = []) {
        self.takes = takes
        self.plainWords = plainWords
    }
}

public final class TranscriptStore: Sendable {
    let pool: DatabasePool
    private let revision = Mutex(0)

    /// Posted (with the store as the object) after a write that can change what the achievements read without changing the
    /// take count: edits appended, a correction answered, a take deleted.
    public static let achievementInputsChanged = Notification.Name("com.codeswhat.mouthtype.achievementInputsChanged")

    /// Goes up on every write that feeds the achievement queries (edits, correction answers, deletes, column updates). A cached
    /// read made at the same revision is still good.
    public var inputsRevision: Int { revision.withLock { $0 } }

    func inputsChanged(notify: Bool) {
        revision.withLock { $0 &+= 1 }
        if notify { NotificationCenter.default.post(name: Self.achievementInputsChanged, object: self) }
    }

    public static func defaultURL() -> URL {
        SupportRoot.url()
            .appendingPathComponent("Mouthtype", isDirectory: true)
            .appendingPathComponent("mouthtype.sqlite")
    }

    /// Rebuilds the search index. Replaceable so a test can make the rebuild fail.
    let rebuild: @Sendable (Database) throws -> Void

    public convenience init(url: URL = TranscriptStore.defaultURL()) throws {
        try self.init(url: url, rebuild: Self.rebuildSearchIndex)
    }

    init(url: URL, rebuild: @escaping @Sendable (Database) throws -> Void) throws {
        self.rebuild = rebuild
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        pool = try DatabasePool(path: url.path)
        let migrator = Self.migrator
        guard try !pool.read({ try migrator.hasBeenSuperseded($0) }) else { throw TranscriptStoreError.newerSchema }
        try migrator.migrate(pool)
    }

    /// Whether `error` is SQLite reporting a damaged database file, the signal that the search index needs rebuilding.
    public static func isCorrupt(_ error: Error) -> Bool {
        (error as? DatabaseError)?.resultCode == .SQLITE_CORRUPT
    }

    /// Drops the search index and rebuilds it from the dictation rows, leaving secure and empty takes out.
    static func rebuildSearchIndex(_ db: Database) throws {
        try db.execute(
            sql: """
                DROP TABLE take_search;
                CREATE VIRTUAL TABLE take_search USING fts5(raw_text, final_text, app_name);
                INSERT INTO take_search(rowid, raw_text, final_text, app_name)
                    SELECT rowid, raw_text, final_text, app_name FROM dictation
                    WHERE final_text IS NOT NULL AND TRIM(final_text) != '' AND COALESCE(is_secure, 0) = 0;
                """)
    }

    /// Checks the whole search index and rebuilds it if it is damaged. This used to run on every open and cost up to a few
    /// hundred milliseconds at a large history, so it now belongs to idle maintenance after launch. Damage that shows up
    /// before it runs is repaired by the first search or write that hits it.
    public func verifySearchIndex() throws {
        // Not `writing`: a rebuild that fails throws once to the caller instead of being retried.
        try pool.write { db in
            do {
                try db.execute(sql: "INSERT INTO take_search(take_search) VALUES ('integrity-check')")
            } catch  where Self.isCorrupt(error) {
                try rebuild(db)
                try db.execute(sql: "INSERT INTO take_search(take_search) VALUES ('integrity-check')")
            }
        }
    }

    /// Rebuilds the search index in its own transaction, for a read or write that found it damaged. A rebuild that fails
    /// (damage outside the index) throws once and is not retried.
    public func repairSearchIndex() throws {
        let rebuild = rebuild
        try pool.write { db in try rebuild(db) }
    }

    /// `pool.write`, except a write that runs into a damaged search index (its triggers touch it) rebuilds the index and
    /// runs once more. The failed attempt rolled back, so the retry starts clean.
    func writing<T>(_ updates: (Database) throws -> T) throws -> T {
        do {
            return try pool.write(updates)
        } catch  where Self.isCorrupt(error) {
            try repairSearchIndex()
            return try pool.write(updates)
        }
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(
                sql: """
                    CREATE TABLE dictation (
                        id TEXT PRIMARY KEY NOT NULL,
                        started_at REAL NOT NULL,
                        utc_offset_s INTEGER NOT NULL,
                        local_day TEXT NOT NULL,
                        mode TEXT NOT NULL,
                        trigger TEXT NOT NULL,
                        status TEXT NOT NULL,
                        error_message TEXT,

                        capture_start_ms INTEGER, first_sample_ms INTEGER, first_nonzero_ms INTEGER,
                        speech_onset_ms INTEGER, key_up_ms INTEGER, asr_done_ms INTEGER,
                        cleanup_done_ms INTEGER, insert_done_ms INTEGER,

                        audio_ms INTEGER, voiced_ms INTEGER, audio_path TEXT, audio_expires_at REAL,
                        input_device_uid TEXT, input_device_name TEXT, input_transport TEXT, sample_rate_hz INTEGER,
                        rms_db REAL, peak_db REAL, noise_floor_db REAL,

                        asr_engine_id TEXT, asr_model_rev TEXT, asr_ms INTEGER, asr_confidence REAL, language TEXT,
                        word_timings_json TEXT, boost_terms_applied_json TEXT,

                        raw_text TEXT, det_text TEXT, final_text TEXT,
                        words_raw INTEGER, words_final INTEGER, chars_final INTEGER,

                        cleaner_id TEXT, cleaner_rev TEXT, cleanup_level TEXT, style TEXT,
                        cleanup_ms INTEGER, cleanup_outcome TEXT, prompt_sha TEXT,

                        app_bundle_id TEXT, app_name TEXT, url_domain TEXT, window_title TEXT,
                        category TEXT, field_role TEXT, is_secure INTEGER,

                        insert_method TEXT, insert_outcome TEXT, focus_moved INTEGER, paste_receipt_ms INTEGER,

                        retry_of TEXT, app_version TEXT, os_version TEXT
                    );
                    CREATE INDEX dictation_local_day ON dictation(local_day);
                    CREATE INDEX dictation_started_at ON dictation(started_at);
                    CREATE INDEX dictation_status ON dictation(status);

                    CREATE TABLE edit_op (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        dictation_id TEXT NOT NULL REFERENCES dictation(id) ON DELETE CASCADE,
                        stage TEXT NOT NULL,
                        kind TEXT NOT NULL,
                        from_text TEXT,
                        to_text TEXT,
                        word_delta INTEGER NOT NULL DEFAULT 0,
                        position INTEGER NOT NULL DEFAULT 0
                    );
                    CREATE INDEX edit_op_dictation_id ON edit_op(dictation_id);
                    """)
        }
        migrator.registerMigration("v2") { db in
            try db.execute(
                sql: """
                    CREATE TABLE correction (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        dictation_id TEXT NOT NULL REFERENCES dictation(id) ON DELETE CASCADE,
                        kind TEXT NOT NULL DEFAULT 'remember',
                        heard TEXT NOT NULL,
                        corrected TEXT NOT NULL,
                        accepted INTEGER,
                        created_at REAL NOT NULL
                    );
                    CREATE INDEX correction_dictation_id ON correction(dictation_id);
                    """)
        }
        migrator.registerMigration("v3") { db in
            // Covers the Stats and Records aggregates so they read one index and never the dictation rows.
            try db.execute(
                sql: """
                    CREATE INDEX dictation_stats ON dictation(local_day, words_final, started_at, voiced_ms, audio_ms, is_secure)
                    WHERE words_final > 0 AND COALESCE(is_secure, 0) = 0;
                    """)
        }
        migrator.registerMigration("v4-history-search") { db in
            try db.execute(
                sql: """
                    CREATE VIRTUAL TABLE take_search USING fts5(raw_text, final_text, app_name);
                    INSERT INTO take_search(rowid, raw_text, final_text, app_name)
                        SELECT rowid, raw_text, final_text, app_name FROM dictation
                        WHERE final_text IS NOT NULL AND TRIM(final_text) != '' AND COALESCE(is_secure, 0) = 0;
                    CREATE TRIGGER take_search_insert AFTER INSERT ON dictation BEGIN
                        INSERT INTO take_search(rowid, raw_text, final_text, app_name)
                            SELECT new.rowid, new.raw_text, new.final_text, new.app_name
                            WHERE new.final_text IS NOT NULL AND TRIM(new.final_text) != '' AND COALESCE(new.is_secure, 0) = 0;
                    END;
                    CREATE TRIGGER take_search_update AFTER UPDATE OF raw_text, final_text, app_name, is_secure ON dictation BEGIN
                        DELETE FROM take_search WHERE rowid = old.rowid;
                        INSERT INTO take_search(rowid, raw_text, final_text, app_name)
                            SELECT new.rowid, new.raw_text, new.final_text, new.app_name
                            WHERE new.final_text IS NOT NULL AND TRIM(new.final_text) != '' AND COALESCE(new.is_secure, 0) = 0;
                    END;
                    CREATE TRIGGER take_search_delete AFTER DELETE ON dictation BEGIN
                        DELETE FROM take_search WHERE rowid = old.rowid;
                    END;
                    """)
        }
        migrator.registerMigration("v5-scrub-secure-takes") { db in
            // Takes from secure fields keep no transcript, timings or search entry. Rows from before this can't be told
            // apart (a stuck Secure Input marked them the same way), so every one of them is scrubbed. The audio goes with
            // the next retention sweep, which removes the WAV of any secure row that still points at one.
            try db.execute(
                sql: """
                    UPDATE dictation SET raw_text = NULL, det_text = NULL, final_text = NULL, word_timings_json = NULL,
                        words_raw = NULL, words_final = 0, chars_final = 0
                    WHERE is_secure = 1;
                    DELETE FROM edit_op WHERE dictation_id IN (SELECT id FROM dictation WHERE is_secure = 1);
                    DELETE FROM correction WHERE dictation_id IN (SELECT id FROM dictation WHERE is_secure = 1);
                    DELETE FROM take_search WHERE rowid IN (SELECT rowid FROM dictation WHERE is_secure = 1);
                    """)
        }
        migrator.registerMigration("v6-achievement-covering-index") { db in
            // The achievement scans also read app_name, mode and utc_offset_s, which v3 left out, so they went to the table.
            try db.execute(
                sql: """
                    DROP INDEX dictation_stats;
                    CREATE INDEX dictation_stats ON dictation(
                        local_day, words_final, started_at, voiced_ms, audio_ms, is_secure, app_name, mode, utc_offset_s)
                    WHERE words_final > 0 AND COALESCE(is_secure, 0) = 0;
                    """)
        }
        migrator.registerMigration("v7-language-candidates") { db in
            // An Auto take with several candidate languages has no resolved language, so recovery needs the list itself.
            try db.execute(sql: "ALTER TABLE dictation ADD COLUMN language_candidates TEXT")
        }
        migrator.registerMigration("v8-take-rerun") { db in
            try db.execute(
                sql: """
                    ALTER TABLE dictation ADD COLUMN rerun_text TEXT;
                    CREATE TRIGGER dictation_clear_rerun AFTER UPDATE OF final_text, is_secure ON dictation
                    WHEN new.rerun_text IS NOT NULL
                        AND (new.final_text IS NOT old.final_text OR new.final_text IS NULL OR new.is_secure = 1)
                    BEGIN
                        UPDATE dictation SET rerun_text = NULL WHERE id = new.id;
                    END;
                    """)
        }
        migrator.registerMigration("v9-imported-history") { db in
            // Which app a take was imported from. NULL for every take dictated here.
            try db.execute(sql: "ALTER TABLE dictation ADD COLUMN imported_from TEXT")
            // Takes dictated here, newest first, so a large import newer than them isn't walked to reach one.
            try db.execute(sql: "CREATE INDEX dictation_dictated ON dictation(started_at) WHERE imported_from IS NULL")
        }
        migrator.registerMigration("v10-translated-takes") { db in
            // The language final_text was translated into. NULL when it wasn't, and for every take saved before this.
            try db.execute(sql: "ALTER TABLE dictation ADD COLUMN translated_to TEXT")
        }
        return migrator
    }

    // MARK: Staged writes

    /// Inserts the row at key-down. Returns its id.
    @discardableResult
    public func begin(_ start: DictationStart) throws -> String {
        let offset = start.timeZone.secondsFromGMT(for: start.startedAt)
        let target = start.target
        try writing { db in
            try db.execute(
                sql: """
                    INSERT INTO dictation (id, started_at, utc_offset_s, local_day, mode, trigger, status,
                        app_bundle_id, app_name, url_domain, window_title, category, field_role, is_secure,
                        retry_of, app_version, os_version, language, language_candidates)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    start.id, start.startedAt.timeIntervalSince1970, offset,
                    Streaks.localDay(for: start.startedAt, in: start.timeZone),
                    start.mode.rawValue, start.trigger.rawValue, DictationStatus.started,
                    target.bundleID, target.appName, target.urlDomain, target.windowTitle,
                    target.category, target.fieldRole, target.isSecure,
                    start.retryOf, start.appVersion, start.osVersion, start.language,
                    start.languageCandidates.flatMap { $0.isEmpty ? nil : $0.joined(separator: ",") },
                ])
        }
        return start.id
    }

    /// A hold that became a hands-free recording: the row opened at key-down as hold/fn.
    public func recordLock(_ id: String, mode: DictationMode, trigger: DictationTrigger) throws {
        try update(id, [("mode", mode.rawValue), ("trigger", trigger.rawValue)])
    }

    public func recordCapture(_ id: String, _ capture: CaptureRecord) throws {
        var columns: [(String, (any DatabaseValueConvertible)?)] = [
            ("status", DictationStatus.recorded),
            ("capture_start_ms", capture.captureStartMs), ("first_sample_ms", capture.firstSampleMs),
            ("first_nonzero_ms", capture.firstNonzeroMs), ("speech_onset_ms", capture.speechOnsetMs),
            ("key_up_ms", capture.keyUpMs), ("audio_ms", capture.audioMs), ("voiced_ms", capture.voicedMs),
            ("audio_path", capture.audioPath), ("audio_expires_at", capture.audioExpiresAt?.timeIntervalSince1970),
            ("input_device_uid", capture.inputDeviceUID), ("input_device_name", capture.inputDeviceName),
            ("input_transport", capture.inputTransport), ("sample_rate_hz", capture.sampleRateHz),
            ("rms_db", capture.rmsDb), ("peak_db", capture.peakDb), ("noise_floor_db", capture.noiseFloorDb),
        ]
        if let language = capture.language { columns.append(("language", language)) }
        if let candidates = capture.languageCandidates, !candidates.isEmpty {
            columns.append(("language_candidates", candidates.joined(separator: ",")))
        }
        try update(id, columns)
    }

    public func recordTranscription(_ id: String, _ record: TranscriptionRecord) throws {
        let t = record.transcription
        // A paused take keeps no text, word timings or boost terms, only the counts Stats reads.
        let timings = record.keepsText ? String(decoding: try JSONEncoder().encode(t.words), as: UTF8.self) : nil
        let boost = record.keepsText ? try record.boostTerms.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) } : nil
        try update(
            id,
            [
                ("status", DictationStatus.transcribed),
                ("asr_engine_id", t.engineID), ("asr_model_rev", t.modelRevision),
                ("asr_ms", Int((t.processingSeconds * 1000).rounded())),
                ("asr_confidence", t.confidence.map { Double($0) }), ("language", record.language),
                ("word_timings_json", timings), ("boost_terms_applied_json", boost),
                ("asr_done_ms", record.asrDoneMs), ("speech_onset_ms", record.speechOnsetMs),
                ("raw_text", record.keepsText ? record.rawText : nil), ("words_raw", TextMetrics.spokenWordCount(record.rawText)),
            ])
    }

    public func recordInsertion(_ id: String, _ record: InsertionRecord) throws {
        try update(id, Self.insertionColumns(record))
    }

    private static func insertionColumns(_ record: InsertionRecord) -> [(String, (any DatabaseValueConvertible)?)] {
        let cleanup = record.cleanup
        // Stats times these words against the audio, so a translated take counts what was said.
        var wordsFinal = TextMetrics.spokenWordCount(record.finalText)
        if record.translatedTo != nil, !record.finalText.isEmpty, let spoken = record.detText {
            let count = TextMetrics.spokenWordCount(spoken)
            if count > 0 { wordsFinal = count }
        }
        var columns: [(String, (any DatabaseValueConvertible)?)] = [
            ("status", DictationStatus.inserted),
            ("final_text", record.keepsText ? record.finalText : nil), ("det_text", record.keepsText ? record.detText : nil),
            ("words_final", wordsFinal), ("chars_final", record.finalText.count),
            // Written with final_text, so it only ever describes the text kept there.
            ("translated_to", record.keepsText && !record.finalText.isEmpty ? record.translatedTo : nil),
            ("cleaner_id", cleanup?.cleanerID), ("cleaner_rev", cleanup?.cleanerRev),
            ("cleanup_level", cleanup?.level), ("style", cleanup?.style), ("cleanup_ms", cleanup?.ms),
            ("cleanup_outcome", cleanup?.outcome), ("prompt_sha", cleanup?.promptSha),
            ("cleanup_done_ms", cleanup?.doneMs),
            ("insert_method", record.method), ("insert_outcome", record.outcome),
            ("focus_moved", record.focusMoved), ("paste_receipt_ms", record.pasteReceiptMs),
            ("insert_done_ms", record.insertDoneMs),
        ]
        if let target = record.target {
            columns += [
                ("app_bundle_id", target.bundleID), ("app_name", target.appName), ("url_domain", target.urlDomain),
                ("window_title", target.windowTitle), ("category", target.category), ("field_role", target.fieldRole),
                ("is_secure", target.isSecure),
            ]
        }
        return columns
    }

    /// Settles an insertion after the fact: what the read-back verdict was, and how long the target took to read the
    /// paste. A nil `pasteReceiptMs` leaves the column as it was.
    public func recordInsertVerdict(_ id: String, outcome: String, pasteReceiptMs: Int? = nil) throws {
        var columns: [(String, (any DatabaseValueConvertible)?)] = [("insert_outcome", outcome)]
        if let pasteReceiptMs { columns.append(("paste_receipt_ms", pasteReceiptMs)) }
        try update(id, columns)
    }

    /// Ends an attempt that produced no insertion: cancelled, too_short, empty or failed.
    public func finish(_ id: String, status: DictationStatus, errorMessage: String? = nil) throws {
        switch status {
        case .cancelled, .tooShort, .empty, .failed: break
        default: throw TranscriptStoreError.notTerminal(status)
        }
        try update(id, [("status", status), ("error_message", errorMessage)])
    }

    /// Ends a take that started in a secure field without an insertion (cancelled, too_short, empty or failed) and
    /// scrubs what it said in the same transaction, so a terminal row never keeps a transcript, timings or edits.
    public func finishSecure(_ id: String, status: DictationStatus, errorMessage: String? = nil) throws {
        switch status {
        case .cancelled, .tooShort, .empty, .failed: break
        default: throw TranscriptStoreError.notTerminal(status)
        }
        try writing { db in
            try db.execute(
                sql: "UPDATE dictation SET status = ?, error_message = ? WHERE id = ?",
                arguments: [status, errorMessage, id])
            if db.changesCount == 0 { throw TranscriptStoreError.unknownDictation(id) }
            try Self.scrub(db, id)
        }
        inputsChanged(notify: true)
    }

    /// Puts a cancelled dictation back to `started`, for an Undo that runs it after all. Only a cancelled row can be
    /// reopened; the staged writes then carry on from the capture.
    public func reopen(_ id: String) throws {
        try writing { db in
            guard
                let status = try DictationStatus.fetchOne(
                    db, sql: "SELECT status FROM dictation WHERE id = ?", arguments: [id]
                )
            else { throw TranscriptStoreError.unknownDictation(id) }
            guard status == .cancelled else { throw TranscriptStoreError.notCancelled(status) }
            try db.execute(
                sql: "UPDATE dictation SET status = ?, error_message = NULL WHERE id = ?",
                arguments: [DictationStatus.started, id]
            )
        }
    }

    public func appendEdits(_ id: String, _ edits: [EditOp]) throws {
        try writing { db in
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM dictation WHERE id = ?)", arguments: [id]) == true else {
                throw TranscriptStoreError.unknownDictation(id)
            }
            for edit in edits {
                try db.execute(
                    sql: """
                        INSERT INTO edit_op (dictation_id, stage, kind, from_text, to_text, word_delta, position)
                        VALUES (?, ?, ?, ?, ?, ?, ?)
                        """, arguments: [id, edit.stage, edit.kind.rawValue, edit.fromText, edit.toText, edit.wordDelta, edit.position])
            }
        }
        inputsChanged(notify: !edits.isEmpty)
    }

    /// Records that a spelling was offered, with no answer yet. Returns the row to settle with `recordCorrectionOutcome`.
    @discardableResult
    public func recordCorrectionOffer(
        dictationID: String, kind: CorrectionKind = .remember, heard: String, corrected: String, at date: Date = Date()
    ) throws -> Int64 {
        try writing { db in
            try db.execute(
                sql: """
                    INSERT INTO correction (dictation_id, kind, heard, corrected, accepted, created_at)
                    VALUES (?, ?, ?, ?, NULL, ?)
                    """, arguments: [dictationID, kind.rawValue, heard, corrected, date.timeIntervalSince1970])
            return db.lastInsertedRowID
        }
    }

    /// `true` when the user accepted, `false` when they declined, `nil` for no answer (the card timed out or was replaced).
    public func recordCorrectionOutcome(_ id: Int64, accepted: Bool?) throws {
        try writing { db in
            try db.execute(sql: "UPDATE correction SET accepted = ? WHERE id = ?", arguments: [accepted, id])
        }
        inputsChanged(notify: true)
    }

    public func corrections(dictationID: String) throws -> [CorrectionRecord] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM correction WHERE dictation_id = ? ORDER BY id", arguments: [dictationID]).map {
                CorrectionRecord(
                    id: $0["id"], dictationID: $0["dictation_id"], kind: CorrectionKind(rawValue: $0["kind"]) ?? .remember,
                    heard: $0["heard"], corrected: $0["corrected"], accepted: $0["accepted"], createdAt: $0["created_at"]
                )
            }
        }
    }

    /// Deletes the take. With an `archive`, its archived WAV and in-progress copy go first, so no audio outlives its row:
    /// a file that can't be removed throws and leaves the row, and the delete can be tried again. A stored audio path
    /// outside the archive goes too when it is named for this take.
    public func delete(_ id: String, archive: AudioArchive? = nil) throws {
        if let archive {
            let stored = try pool.read { db in
                try String.fetchOne(db, sql: "SELECT audio_path FROM dictation WHERE id = ?", arguments: [id])
            }
            let extra = [stored.map { URL(fileURLWithPath: $0) }].compactMap { $0 }.filter { $0.lastPathComponent == "\(id).wav" }
            try archive.removeStrict(id: id, also: extra)
        }
        try writing { db in try db.execute(sql: "DELETE FROM dictation WHERE id = ?", arguments: [id]) }
        inputsChanged(notify: true)
    }

    /// Ends a take from a secure field in one transaction: the insertion outcome is recorded with no text and everything
    /// the take said is dropped in the same write, so a crash can't leave a terminal row holding a transcript. The audio
    /// pointer stays until the files are gone (`AudioRetentionMaintenance` clears it), so a failed delete is retried.
    public func finishSecureTake(_ id: String, _ record: InsertionRecord) throws {
        var columns = Self.insertionColumns(record)
        columns += [("is_secure", true)]
        try writing { db in
            let assignments = columns.map { "\($0.0) = ?" }.joined(separator: ", ")
            var arguments = StatementArguments(columns.map { $0.1 })
            arguments += [id]
            try db.execute(sql: "UPDATE dictation SET \(assignments) WHERE id = ?", arguments: arguments)
            if db.changesCount == 0 { throw TranscriptStoreError.unknownDictation(id) }
            try Self.scrub(db, id)
        }
        inputsChanged(notify: true)
    }

    /// Drops everything a take from a secure field said: the transcript columns, word timings, edits, offered
    /// corrections and its search entry (the `take_search_update` trigger removes it). The row stays as a stub marked
    /// secure, so the counts that leave secure rows out read the same. The audio pointer stays; retention removes the
    /// files and then clears it.
    public func scrubSecureTake(_ id: String) throws {
        try writing { db in try Self.scrub(db, id) }
        inputsChanged(notify: true)
    }

    private static func scrub(_ db: Database, _ id: String) throws {
        try db.execute(
            sql: """
                UPDATE dictation SET raw_text = NULL, det_text = NULL, final_text = NULL, word_timings_json = NULL, boost_terms_applied_json = NULL,
                    words_raw = NULL, words_final = 0, chars_final = 0, translated_to = NULL, is_secure = 1
                WHERE id = ?
                """, arguments: [id])
        if db.changesCount == 0 { throw TranscriptStoreError.unknownDictation(id) }
        try db.execute(sql: "DELETE FROM edit_op WHERE dictation_id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM correction WHERE dictation_id = ?", arguments: [id])
    }

    /// Every secure-field row with its stored audio path, if any. A scrubbed take can have no pointer yet still own a
    /// final or partial WAV, so the sweep needs all of them.
    public func secureTakes() throws -> [(id: String, audioPath: String?)] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT id, audio_path FROM dictation WHERE is_secure = 1").map { ($0["id"], $0["audio_path"]) }
        }
    }

    /// Every id with a row. Audio whose id is not here is never removed.
    public func dictationIDs() throws -> Set<String> {
        try pool.read { db in Set(try String.fetchAll(db, sql: "SELECT id FROM dictation")) }
    }

    /// The ids among `ids` that have a row. Looks up only what it is given, so a scan that found a few files in the archive
    /// doesn't read every id in the history.
    public func dictationIDs(among ids: [String]) throws -> Set<String> {
        try dictationIDs(among: ids, requiringRawText: false)
    }

    /// Looks up raw text presence for cached recordings in a single read snapshot, without loading the transcripts.
    public func dictationIDsWithRawText(among ids: [String]) throws -> Set<String> {
        try dictationIDs(among: ids, requiringRawText: true)
    }

    private func dictationIDs(among ids: [String], requiringRawText: Bool) throws -> Set<String> {
        guard !ids.isEmpty else { return [] }
        return try pool.read { db in
            var found = Set<String>()
            // Well under SQLite's variable limit.
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = Array(ids[start..<min(start + 500, ids.count)])
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let clause = requiringRawText ? " AND raw_text IS NOT NULL" : ""
                found.formUnion(
                    try String.fetchAll(db, sql: "SELECT id FROM dictation WHERE id IN (\(marks))\(clause)", arguments: StatementArguments(chunk)))
            }
            return found
        }
    }

    /// Failed and never-finished takes. Their audio is kept for recovery until the recovery grace passes.
    public func recoveryAudioIDs() throws -> Set<String> {
        try pool.read { db in
            Set(
                try String.fetchAll(
                    db, sql: "SELECT id FROM dictation WHERE status IN (?, ?, ?, ?)",
                    arguments: [DictationStatus.failed, DictationStatus.started, DictationStatus.recorded, DictationStatus.transcribed]))
        }
    }

    /// Ids and stored paths of every row that still points at audio.
    public func audioPaths() throws -> [(id: String, path: String)] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT id, audio_path FROM dictation WHERE audio_path IS NOT NULL").map { ($0["id"], $0["audio_path"]) }
        }
    }

    /// Clears `audio_path` and `audio_expires_at` for rows whose audio was purged.
    public func clearAudio(ids: [String]) throws {
        try writing { db in
            for id in ids {
                try db.execute(sql: "UPDATE dictation SET audio_path = NULL, audio_expires_at = NULL WHERE id = ?", arguments: [id])
            }
        }
    }

    /// Only known completed takes are eligible, so later recordings and unknown WAVs stay untouched.
    public func audioRetentionCandidateIDs() throws -> Set<String> {
        try pool.read { db in
            Set(
                try String.fetchAll(
                    db, sql: "SELECT id FROM dictation WHERE status IN (?, ?, ?, ?)",
                    arguments: [
                        DictationStatus.inserted, DictationStatus.cancelled, DictationStatus.tooShort, DictationStatus.empty,
                    ]))
        }
    }

    // MARK: Reads

    public func dictation(id: String) throws -> DictationRecord? {
        try pool.read { db in try DictationRecord.fetchOne(db, sql: "SELECT * FROM dictation WHERE id = ?", arguments: [id]) }
    }

    public func editOps(id: String) throws -> [EditOp] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM edit_op WHERE dictation_id = ? ORDER BY id", arguments: [id]).map { row in
                EditOp(
                    stage: row["stage"], kind: EditOp.Kind(rawValue: row["kind"]) ?? .replace,
                    fromText: row["from_text"], toText: row["to_text"], wordDelta: row["word_delta"], position: row["position"]
                )
            }
        }
    }

    static let latestTerminalSQL = """
        SELECT started_at FROM dictation INDEXED BY dictation_dictated
        WHERE status IN (?, ?, ?, ?, ?) AND imported_from IS NULL ORDER BY started_at DESC LIMIT 1
        """

    /// The newest ended attempt's start, including activity after launch. Walks the takes dictated here, newest first.
    public func latestTerminalStartedAt() throws -> Date? {
        try pool.read { db in
            try Double.fetchOne(
                db, sql: Self.latestTerminalSQL,
                arguments: [
                    DictationStatus.inserted, DictationStatus.cancelled, DictationStatus.tooShort,
                    DictationStatus.empty, DictationStatus.failed,
                ]
            ).map { Date(timeIntervalSince1970: $0) }
        }
    }

    /// Rows that never reached an end state (started, recorded or transcribed) and began in `[start, end)`, newest first.
    public func unfinished(from start: Date, before end: Date) throws -> [DictationRecord] {
        try pool.read { db in
            try DictationRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM dictation WHERE status IN (?, ?, ?) AND started_at >= ? AND started_at < ?
                    ORDER BY started_at DESC
                    """,
                arguments: [
                    DictationStatus.started, DictationStatus.recorded, DictationStatus.transcribed,
                    start.timeIntervalSince1970, end.timeIntervalSince1970,
                ])
        }
    }

    public func recent(limit: Int) throws -> [DictationRecord] {
        try pool.read { db in
            try DictationRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM dictation WHERE final_text IS NOT NULL ORDER BY started_at DESC LIMIT ?
                    """, arguments: [limit])
        }
    }

    /// The newest takes with usable text, secure-field rows excluded, filtered in SQL so the limit is the row count.
    /// With `includingAudioOnly` and no search, a completed take whose text was pruned but whose audio is still kept is
    /// listed too, so its recording stays reachable. A search only matches rows that still have text.
    public func recentTakes(
        limit: Int, query: String = "", includingAudioOnly: Bool = false, includingImported: Bool = true
    ) throws -> [TakeRecord] {
        let fetch = { (db: Database) in
            try Self.fetchRecentTakes(
                db, limit: limit, query: query, includingAudioOnly: includingAudioOnly, includingImported: includingImported)
        }
        do {
            return try pool.read(fetch)
        } catch  where Self.isCorrupt(error) && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try repairSearchIndex()
            return try pool.read(fetch)
        }
    }

    /// Home's search: `recentTakes` kept to `days`. An English question or request for a take that finds nothing is tried
    /// once more on the words after that phrase.
    public func historyMatches(
        limit: Int, query: String = "", days: HistoryDays? = nil, includingAudioOnly: Bool = false
    ) throws -> HistoryMatches {
        let fetch = { (db: Database) in
            try Self.fetchHistory(db, limit: limit, query: query, days: days, includingAudioOnly: includingAudioOnly)
        }
        do {
            return try pool.read(fetch)
        } catch  where Self.isCorrupt(error) && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try repairSearchIndex()
            return try pool.read(fetch)
        }
    }

    private static func fetchHistory(
        _ db: Database, limit: Int, query: String, days: HistoryDays?, includingAudioOnly: Bool
    ) throws -> HistoryMatches {
        let takes = try fetchRecentTakes(db, limit: limit, query: query, days: days, includingAudioOnly: includingAudioOnly)
        guard takes.isEmpty, let words = PlainQuestion.keywords(in: query) else { return HistoryMatches(takes: takes) }
        let again = try fetchRecentTakes(
            db, limit: limit, query: words.joined(separator: " "), days: days, includingAudioOnly: includingAudioOnly)
        return HistoryMatches(takes: again, plainWords: again.isEmpty ? [] : words)
    }

    /// One take as it is stored now, for reading its text again at the moment it is copied.
    public func take(id: String) throws -> TakeRecord? {
        try pool.read { db in
            try TakeRecord.fetchOne(db, sql: "SELECT \(TakeRecord.columns) FROM dictation WHERE id = ?", arguments: [id])
        }
    }

    private static func fetchRecentTakes(
        _ db: Database, limit: Int, query: String = "", days: HistoryDays? = nil, includingAudioOnly: Bool = false,
        includingImported: Bool = true
    ) throws -> [TakeRecord] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var search = ""
        var usable = "(final_text IS NOT NULL AND TRIM(final_text) != '')"
        var arguments: StatementArguments = []
        if trimmed.isEmpty {
            if includingAudioOnly {
                usable = "(\(usable) OR (status = ? AND audio_path IS NOT NULL))"
                arguments += [DictationStatus.inserted]
            }
        } else {
            // The index splits words at spaces and punctuation, so it can't find a word inside Chinese, Japanese or Thai.
            // Those words are looked for in the text itself, and every other word stays with the index, which folds case
            // and accents beyond ASCII.
            let terms = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
            let unspaced = terms.filter { $0.contains(where: TextScript.isSpaceless) }
            let indexed = terms.filter { !$0.contains(where: TextScript.isSpaceless) }.joined(separator: " ")
            if let pattern = FTS5Pattern(matchingAllPrefixesIn: indexed) {
                search = " AND rowid IN (SELECT rowid FROM take_search WHERE take_search MATCH ?)"
                arguments += [pattern.rawPattern]
            } else if unspaced.isEmpty {
                return []
            }
            for term in unspaced {
                search += """
                     AND (instr(lower(final_text), lower(?)) > 0 OR instr(lower(raw_text), lower(?)) > 0
                        OR instr(lower(app_name), lower(?)) > 0)
                    """
                arguments += [term, term, term]
            }
        }
        // In the query itself, so the limit counts rows inside the range.
        var range = ""
        if let days {
            range = " AND local_day BETWEEN ? AND ?"
            arguments += [days.first, days.last]
        }
        arguments += [limit]
        return try TakeRecord.fetchAll(
            db,
            sql: """
                SELECT \(TakeRecord.columns) FROM dictation
                WHERE \(usable) AND COALESCE(is_secure, 0) = 0
                \(includingImported ? "" : " AND imported_from IS NULL")
                \(search)\(range)
                ORDER BY started_at DESC, id DESC LIMIT ?
                """, arguments: arguments)
    }

    /// Calls `onChange` on the main queue with `historyMatches` now and again whenever the dictation table changes: a new take, a
    /// status change, or audio saved, expired or purged. Reads happen off the main thread.
    public func observeHistory(
        limit: Int, query: String = "", days: HistoryDays? = nil, includingAudioOnly: Bool = false,
        onError: @escaping @Sendable (Error) -> Void, onChange: @escaping @Sendable (HistoryMatches) -> Void
    ) -> TakesObservation {
        let observation = ValueObservation.tracking { db in
            try Self.fetchHistory(db, limit: limit, query: query, days: days, includingAudioOnly: includingAudioOnly)
        }
        let cancellable = observation.start(in: pool, scheduling: .async(onQueue: .main), onError: onError, onChange: onChange)
        return TakesObservation(cancellable)
    }

    /// Walks the takes dictated here newest first and stops at the first usable one, so imported history costs it
    /// nothing. It does pass every newer take that can't be used, such as one with no text left. Left to itself the
    /// planner picks the status index and sorts every inserted row.
    static let lastTranscriptSQL = """
        SELECT id, started_at, final_text FROM dictation INDEXED BY dictation_dictated
        WHERE status = ? AND imported_from IS NULL AND final_text IS NOT NULL AND TRIM(final_text) != ''
            AND COALESCE(is_secure, 0) = 0
        ORDER BY started_at DESC LIMIT 1
        """

    public func lastTranscript() throws -> String? {
        try lastTranscriptTake()?.text
    }

    /// The take `lastTranscript` reads, with the id and start time Paste Last needs to know when that take goes away.
    public func lastTranscriptTake() throws -> LastTranscriptTake? {
        try pool.read { db in
            guard let row = try Row.fetchOne(db, sql: Self.lastTranscriptSQL, arguments: [DictationStatus.inserted]) else { return nil }
            return LastTranscriptTake(id: row["id"], startedAt: Date(timeIntervalSince1970: row["started_at"]), text: row["final_text"])
        }
    }

    public func savedRecordingCandidates(from start: Date, before launch: Date) throws -> [DictationRecord] {
        try pool.read { db in
            try DictationRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM dictation WHERE started_at >= ? AND COALESCE(is_secure, 0) = 0
                        AND (status = ? OR (status IN (?, ?, ?) AND started_at < ?))
                    ORDER BY started_at DESC
                    """,
                arguments: [
                    start.timeIntervalSince1970, DictationStatus.failed,
                    DictationStatus.started, DictationStatus.recorded, DictationStatus.transcribed, launch.timeIntervalSince1970,
                ])
        }
    }

    /// Calls `onChange` on the main queue now and whenever the rows `savedRecordingCandidates` would list change: a take that
    /// failed, a leftover one that was recovered, discarded, deleted or lost its audio or its text. A take that is only in progress this
    /// session, or that finishes normally, never matches, so a successful take stays silent. Reads happen off the main thread.
    public func observeSavedRecordings(
        before launch: Date, onError: @escaping @Sendable (Error) -> Void, onChange: @escaping @Sendable () -> Void
    ) -> TakesObservation {
        let observation = ValueObservation.tracking { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT id, status, audio_path, raw_text IS NOT NULL AS has_text FROM dictation WHERE COALESCE(is_secure, 0) = 0
                        AND (status = ? OR (status IN (?, ?, ?) AND started_at < ?))
                    ORDER BY id
                    """,
                arguments: [
                    DictationStatus.failed, DictationStatus.started, DictationStatus.recorded, DictationStatus.transcribed,
                    launch.timeIntervalSince1970,
                ]
            ).map { SavedRowSignature(id: $0["id"], status: $0["status"], audioPath: $0["audio_path"], hasText: $0["has_text"]) }
        }.removeDuplicates()
        let cancellable = observation.start(in: pool, scheduling: .async(onQueue: .main), onError: onError, onChange: { _ in onChange() })
        return TakesObservation(cancellable)
    }

    private struct SavedRowSignature: Equatable, Sendable {
        var id: String
        var status: String
        var audioPath: String?
        var hasText: Bool
    }

    /// `now` and `timeZone` are injected; nothing in here reads the clock.
    public func stats(now: Date, timeZone: TimeZone = .current) throws -> StatsSummary {
        let today = Streaks.localDay(for: now, in: timeZone)
        return try pool.read { db in
            let wordsToday =
                try Int.fetchOne(
                    db, sql: "SELECT COALESCE(SUM(words_final), 0) FROM dictation WHERE local_day = ?", arguments: [today]
                ) ?? 0

            let recent = try Row.fetchAll(db, sql: Self.recentPaceSQL)
            let words = recent.reduce(0) { $0 + ($1["words_final"] as Int) }
            let durationMs = recent.reduce(0) { $0 + ($1["duration_ms"] as Int? ?? 0) }
            let wpm = durationMs > 0 ? Double(words) / (Double(durationMs) / 60_000) : 0

            let days = try String.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT local_day FROM dictation
                    WHERE words_final > 0 AND COALESCE(is_secure, 0) = 0 ORDER BY local_day
                    """
            )
            let streaks = Streaks.compute(days: days, today: today)
            return StatsSummary(
                wordsToday: wordsToday, recentWPM: wpm,
                currentStreakDays: streaks.current, longestStreakDays: streaks.longest
            )
        }
    }

    static let wpmSampleSize = 100
    static let wpmMaxAudioMs = 400_000
    /// The newest takes that have a pace to measure, for recent words per minute.
    static let recentPaceSQL = """
        SELECT words_final, COALESCE(voiced_ms, audio_ms) AS duration_ms FROM dictation INDEXED BY dictation_dictated
        WHERE imported_from IS NULL AND words_final > 0 AND audio_ms < \(wpmMaxAudioMs)
        ORDER BY started_at DESC LIMIT \(wpmSampleSize)
        """

    // MARK: Internals

    private func update(_ id: String, _ columns: [(String, (any DatabaseValueConvertible)?)]) throws {
        let assignments = columns.map { "\($0.0) = ?" }.joined(separator: ", ")
        var arguments = StatementArguments(columns.map { $0.1 })
        arguments += [id]
        try writing { db in
            try db.execute(sql: "UPDATE dictation SET \(assignments) WHERE id = ?", arguments: arguments)
            if db.changesCount == 0 { throw TranscriptStoreError.unknownDictation(id) }
        }
        inputsChanged(notify: false)
    }
}

/// The newest inserted take with usable text.
public struct LastTranscriptTake: Equatable, Sendable {
    public let id: String
    public let startedAt: Date
    public let text: String

    public init(id: String, startedAt: Date, text: String) {
        self.id = id
        self.startedAt = startedAt
        self.text = text
    }
}
