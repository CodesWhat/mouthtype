import Foundation
import GRDB

extension TranscriptStore {
    /// What a take says about its words, as the columns that go when the text does: the transcript, its word timings, the
    /// boost terms applied and where it was typed (window title, page domain). Counts, days, apps and timings stay, so
    /// Stats, streaks and achievements read the same.
    static let textColumnsScrub = """
        raw_text = NULL, det_text = NULL, final_text = NULL, word_timings_json = NULL, boost_terms_applied_json = NULL,
        window_title = NULL, url_domain = NULL
        """

    /// Saves the latest rerun beside the original. The write requires the same finished take with its text still retained.
    @discardableResult
    public func saveRerun(id: String, original: String, text: String) throws -> Bool {
        guard !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return false }

        return try writing { db in
            try db.execute(
                sql: """
                    UPDATE dictation SET rerun_text = ?
                    WHERE id = ? AND status = ? AND COALESCE(is_secure, 0) = 0 AND final_text = ?
                    """, arguments: [text, id, DictationStatus.inserted, original])
            return db.changesCount > 0
        }
    }

    /// Wipes the history: every take's text and audio goes, and Stats, streaks and trophies keep what they had.
    ///
    /// A completed, non-secure take stays as a text-free stub (the same shape a secure-field take leaves) because its word
    /// count, day, app and timings are what the totals are built from. A failed or empty take that carries a snippet edit or an
    /// accepted remembered correction stays too, scrubbed the same way, because the trophies count those on any non-secure take.
    /// Everything else, failed and cancelled attempts, unfinished rows, imported takes and secure-field stubs, counts toward nothing and is deleted. The audio goes first and strictly, so a
    /// file that can't be removed throws and leaves the rows for a retry. With no `archive` only the stored paths are cleared.
    public func clearHistory(archive: AudioArchive? = nil) throws {
        if let archive {
            let stored = try pool.read { db in
                try Row.fetchAll(db, sql: "SELECT id, audio_path FROM dictation WHERE audio_path IS NOT NULL").map {
                    (id: $0["id"] as String, path: $0["audio_path"] as String)
                }
            }
            // A stored path outside the archive goes too when it is named for its take, like a single delete.
            let extra = stored.compactMap { entry -> URL? in
                let url = URL(fileURLWithPath: entry.path)
                return url.lastPathComponent == "\(entry.id).wav" ? url : nil
            }
            try archive.removeAll(also: extra)
        }
        try writing { db in
            try db.execute(
                sql: """
                    DELETE FROM dictation WHERE imported_from IS NOT NULL OR COALESCE(is_secure, 0) = 1
                        OR (status != ?
                            AND NOT EXISTS (SELECT 1 FROM edit_op e WHERE e.dictation_id = dictation.id AND e.stage = 'snippet')
                            AND NOT EXISTS (
                                SELECT 1 FROM correction c
                                WHERE c.dictation_id = dictation.id AND c.kind = 'remember' AND c.accepted = 1))
                    """, arguments: [DictationStatus.inserted])
            try db.execute(
                sql: "UPDATE dictation SET \(Self.textColumnsScrub), error_message = NULL, audio_path = NULL, audio_expires_at = NULL")
            try db.execute(sql: "UPDATE edit_op SET from_text = NULL, to_text = NULL")
            try db.execute(sql: "UPDATE correction SET heard = '', corrected = ''")
            // Merge the search index's segments so the removed text isn't left in its pages.
            try db.execute(sql: "INSERT INTO take_search(take_search) VALUES ('optimize')")
        }
        // Best effort: give the freed pages back and fold the write-ahead log in. The rows are already gone if either fails.
        try? pool.vacuum()
        _ = try? pool.writeWithoutTransaction { try $0.checkpoint(.truncate) }
        inputsChanged(notify: true)
    }
}
