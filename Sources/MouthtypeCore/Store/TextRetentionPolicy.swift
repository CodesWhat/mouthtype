import Foundation
import GRDB
import os

/// How long a take keeps its text. Forever by default, so an upgrade changes nothing until the user picks a limit.
public enum TextRetentionAge: String, CaseIterable, Sendable {
    case forever, days365, days90, days30, days7, day1

    public var seconds: TimeInterval? {
        switch self {
        case .forever: nil
        case .days365: 365 * 86_400
        case .days90: 90 * 86_400
        case .days30: 30 * 86_400
        case .days7: 7 * 86_400
        case .day1: 86_400
        }
    }

    /// Takes that started before this lose their text. Nil keeps every take's text.
    public func cutoff(at date: Date) -> Date? { seconds.map { date.addingTimeInterval(-$0) } }
}

extension TranscriptStore {
    /// How many imported takes `pruneText` deletes in one transaction.
    static let pruneBatch = 1_000
    private static let pruneLog = Logger(subsystem: "com.codeswhat.mouthtype", category: "text-retention")

    /// Drops the text of every take that started before `cutoff`, leaving the row, its counts, day, app, timings and audio
    /// as they were, so Stats still count it. An imported take counts nowhere, so its row is deleted. Safe to repeat.
    /// Returns how many takes lost text.
    ///
    /// The person's own takes go first, in one transaction. Imported takes can number 100,000, so they follow a batch to a
    /// transaction and a new take's write gets in between. A quit part way, or a batch that fails after something was
    /// cleared, leaves the rest for the next run. That includes a take imported while this one is under way.
    @discardableResult
    public func pruneText(olderThan cutoff: Date) throws -> Int {
        let stamp = cutoff.timeIntervalSince1970
        var pruned = try writing { db -> Int in
            try db.execute(
                sql: """
                    UPDATE edit_op SET from_text = NULL, to_text = NULL
                    WHERE (from_text IS NOT NULL OR to_text IS NOT NULL)
                        AND dictation_id IN (SELECT id FROM dictation WHERE started_at < ?)
                    """, arguments: [stamp])
            try db.execute(
                sql: """
                    UPDATE correction SET heard = '', corrected = ''
                    WHERE (heard != '' OR corrected != '')
                        AND dictation_id IN (SELECT id FROM dictation WHERE started_at < ?)
                    """, arguments: [stamp])
            try db.execute(
                sql: """
                    UPDATE dictation SET \(Self.textColumnsScrub)
                    WHERE imported_from IS NULL AND started_at < ? AND (raw_text IS NOT NULL OR det_text IS NOT NULL OR final_text IS NOT NULL
                        OR word_timings_json IS NOT NULL OR boost_terms_applied_json IS NOT NULL
                        OR window_title IS NOT NULL OR url_domain IS NOT NULL)
                    """, arguments: [stamp])
            return db.changesCount
        }
        do {
            let old = try pool.read { db in
                try Int64.fetchAll(db, sql: "SELECT rowid FROM dictation WHERE imported_from IS NOT NULL AND started_at < ?", arguments: [stamp])
            }
            for start in stride(from: 0, to: old.count, by: Self.pruneBatch) {
                let rowids = old[start..<min(start + Self.pruneBatch, old.count)]
                pruned += try writing { db -> Int in
                    // Checked again, as a freed rowid can be taken by a new take.
                    try db.execute(
                        sql: """
                            DELETE FROM dictation WHERE rowid IN (\(databaseQuestionMarks(count: rowids.count)))
                                AND imported_from IS NOT NULL AND started_at < ?
                            """, arguments: StatementArguments(rowids) + [stamp])
                    return db.changesCount
                }
            }
        } catch {
            // Text is already gone, and the caller drops its cached copies by what this returns.
            guard pruned > 0 else { throw error }
            Self.pruneLog.error("imported takes left for the next run: \(String(describing: error), privacy: .public)")
        }
        if pruned > 0 { inputsChanged(notify: true) }
        return pruned
    }
}
