import Foundation
import GRDB

/// Median stage times over the newest completed takes, in milliseconds. A stage is nil when no sampled take recorded it
/// (cleanup is absent for takes that skipped it).
public struct LatencySummary: Sendable, Equatable {
    public var takes: Int
    public var speechMs: Double?
    public var cleanupMs: Double?
    public var insertMs: Double?
    public var keyUpToInsertedMs: Double?

    public init(takes: Int, speechMs: Double?, cleanupMs: Double?, insertMs: Double?, keyUpToInsertedMs: Double?) {
        self.takes = takes
        self.speechMs = speechMs
        self.cleanupMs = cleanupMs
        self.insertMs = insertMs
        self.keyUpToInsertedMs = keyUpToInsertedMs
    }
}

extension TranscriptStore {
    /// Fewer completed takes than this and a median says nothing, so `latencySummary` returns nil.
    static let latencyMinimumTakes = 5

    /// Walks the takes dictated here newest first, as `lastTranscriptSQL` does. Left to itself the planner picks the
    /// status index and sorts every inserted row.
    static let latencySQL = """
        SELECT asr_ms, cleanup_ms, asr_done_ms, cleanup_done_ms, key_up_ms, insert_done_ms FROM dictation INDEXED BY dictation_dictated
        WHERE status = ? AND imported_from IS NULL AND COALESCE(is_secure, 0) = 0 AND COALESCE(insert_outcome, '') != 'not landed'
        ORDER BY started_at DESC LIMIT ?
        """

    /// Medians over the newest `lastN` inserted takes, secure-field and not-landed takes excluded. Nil with fewer than five takes.
    /// Only timings are read, never text. Insert time runs from the end of cleanup, or of speech when cleanup was
    /// skipped, to the end of insertion.
    public func latencySummary(lastN: Int = 50) throws -> LatencySummary? {
        let rows = try pool.read { db in
            try Row.fetchAll(db, sql: Self.latencySQL, arguments: [DictationStatus.inserted, lastN])
        }
        guard rows.count >= Self.latencyMinimumTakes else { return nil }
        var speech: [Double] = []
        var cleanup: [Double] = []
        var insert: [Double] = []
        var total: [Double] = []
        for row in rows {
            let insertDone: Int? = row["insert_done_ms"]
            if let asr: Int = row["asr_ms"], asr >= 0 { speech.append(Double(asr)) }
            if let ms: Int = row["cleanup_ms"], ms >= 0 { cleanup.append(Double(ms)) }
            if let insertDone {
                let cleanupDone: Int? = row["cleanup_done_ms"]
                let cleanupRan = (row["cleanup_ms"] as Int?) != nil
                let asrDone: Int? = row["asr_done_ms"]
                // A take that ran cleanup without recording when it finished has no honest insert time.
                let before = cleanupRan ? cleanupDone : (cleanupDone ?? asrDone)
                if let before, insertDone >= before { insert.append(Double(insertDone - before)) }
                if let keyUp: Int = row["key_up_ms"], insertDone >= keyUp { total.append(Double(insertDone - keyUp)) }
            }
        }
        return LatencySummary(
            takes: rows.count, speechMs: Self.median(speech), cleanupMs: Self.median(cleanup),
            insertMs: Self.median(insert), keyUpToInsertedMs: Self.median(total))
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    }
}
