import Foundation
import GRDB

/// What an import would do, worked out against the history as it is now. Nothing is written to make it.
public struct HistoryImportPlan: Sendable, Equatable {
    public var source: HistoryImportSource
    /// The takes an import would add, in file order.
    public var takes: [ImportedTake]
    public var alreadyImported: Int
    /// Older than the text limit, so the next cleanup would remove their text.
    public var tooOld: Int
    public var unreadable: Int
    public var badTime: Int
    public var noText: Int
    public var tooLong: Int
    public var repeated: Int
    public var firstDate: Date?
    public var lastDate: Date?
}

extension TranscriptStore {
    /// Reads which of the file's takes are new. Blocks, so call it off the main thread. `textCutoff` is the "Keep text
    /// for" limit, nil for Forever.
    public func planHistoryImport(_ file: HistoryImportFile, textCutoff: Date?) throws -> HistoryImportPlan {
        let saved = try dictationIDs(among: file.takes.map(\.id))
        var plan = HistoryImportPlan(
            source: file.source, takes: [], alreadyImported: 0, tooOld: 0, unreadable: file.unreadable, badTime: file.badTime,
            noText: file.noText, tooLong: file.tooLong, repeated: file.repeated)
        for take in file.takes {
            if saved.contains(take.id) {
                plan.alreadyImported += 1
            } else if let textCutoff, take.startedAt < textCutoff {
                plan.tooOld += 1
            } else {
                plan.takes.append(take)
                plan.firstDate = min(plan.firstDate ?? take.startedAt, take.startedAt)
                plan.lastDate = max(plan.lastDate ?? take.startedAt, take.startedAt)
            }
        }
        return plan
    }

    /// Adds the takes in one transaction and returns how many went in. A take whose id already has a row is left as it
    /// is. A failure or a cancel adds none. Blocks, so call it off the main thread.
    ///
    /// An imported row has the `imported` status, no counted words and no audio, which keeps it out of Stats, streaks,
    /// trophies, Paste Last, recovery and audio retention.
    @discardableResult
    public func importHistory(
        _ takes: [ImportedTake], source: HistoryImportSource, timeZone: TimeZone = .current,
        isCancelled: () -> Bool = { false }
    ) throws -> Int {
        try writing { db in
            let insert = try db.cachedStatement(
                sql: """
                    INSERT INTO dictation (id, started_at, utc_offset_s, local_day, mode, trigger, status, raw_text,
                        final_text, words_final, app_name, app_bundle_id, imported_from)
                    VALUES (?, ?, ?, ?, 'imported', 'imported', ?, ?, ?, 0, ?, ?, ?)
                    ON CONFLICT(id) DO NOTHING
                    """)
            var added = 0
            for (index, take) in takes.enumerated() {
                if index.isMultiple(of: 500), isCancelled() { throw CancellationError() }
                try insert.execute(arguments: [
                    take.id, take.startedAt.timeIntervalSince1970, timeZone.secondsFromGMT(for: take.startedAt),
                    Streaks.localDay(for: take.startedAt, in: timeZone), DictationStatus.imported, take.rawText, take.text,
                    take.appName, take.appBundleID, source.rawValue,
                ])
                added += db.changesCount
            }
            if isCancelled() { throw CancellationError() }
            return added
        }
    }

    public func importedTakeCount() throws -> Int {
        try pool.read { db in
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM dictation WHERE status = ? AND imported_from IS NOT NULL",
                arguments: [DictationStatus.imported]) ?? 0
        }
    }

    /// Deletes every imported take and nothing else. Returns how many went.
    @discardableResult
    public func removeImportedHistory() throws -> Int {
        let removed = try writing { db -> Int in
            try db.execute(sql: "DELETE FROM dictation WHERE imported_from IS NOT NULL")
            let removed = db.changesCount
            // Merge the search index's segments so the removed text isn't left in its pages.
            if removed > 0 { try db.execute(sql: "INSERT INTO take_search(take_search) VALUES ('optimize')") }
            return removed
        }
        guard removed > 0 else { return 0 }
        // Best effort, as Clear History does: the rows are already gone if either fails.
        try? pool.vacuum()
        _ = try? pool.writeWithoutTransaction { try $0.checkpoint(.truncate) }
        inputsChanged(notify: true)
        return removed
    }
}
