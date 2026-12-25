import Foundation
import GRDB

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
    /// Drops the text of every take that started before `cutoff`, leaving the row, its counts, day, app, timings and audio
    /// as they were, so Stats still count it. An imported take counts nowhere, so its row is deleted. Safe to repeat.
    /// Returns how many takes lost text.
    @discardableResult
    public func pruneText(olderThan cutoff: Date) throws -> Int {
        let stamp = cutoff.timeIntervalSince1970
        let pruned = try writing { db -> Int in
            try db.execute(sql: "DELETE FROM dictation WHERE imported_from IS NOT NULL AND started_at < ?", arguments: [stamp])
            let imported = db.changesCount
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
                    WHERE started_at < ? AND (raw_text IS NOT NULL OR det_text IS NOT NULL OR final_text IS NOT NULL
                        OR word_timings_json IS NOT NULL OR boost_terms_applied_json IS NOT NULL
                        OR window_title IS NOT NULL OR url_domain IS NOT NULL)
                    """, arguments: [stamp])
            return imported + db.changesCount
        }
        if pruned > 0 { inputsChanged(notify: true) }
        return pruned
    }
}
