import Foundation
import GRDB
import Synchronization

extension TranscriptStore {
    /// Every dictation that produced words, as the plain numbers `StatsEngine` needs. Only counts and timings are
    /// read, never text, and takes from secure fields are left out of every number.
    public func statsSamples() throws -> [DictationSample] {
        try pool.read { db in try Self.fetchStatsSamples(db) }
    }

    static func fetchStatsSamples(_ db: Database) throws -> [DictationSample] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT local_day, started_at, utc_offset_s, app_name, words_final, COALESCE(voiced_ms, audio_ms) AS duration_ms
                FROM dictation WHERE words_final > 0 AND COALESCE(is_secure, 0) = 0 ORDER BY started_at
                """
        ).map {
            DictationSample(
                day: $0["local_day"], startedAt: Date(timeIntervalSince1970: $0["started_at"]),
                words: $0["words_final"], durationMs: $0["duration_ms"],
                utcOffsetSeconds: $0["utc_offset_s"], appName: $0["app_name"]
            )
        }
    }

    /// The lifetime half of the log reduced by SQL: per-day sums plus the two single-row records. Only counts and timings are read, never
    /// text, and secure takes are left out. The WPM rules are the ones in `StatsEngine`.
    static func fetchLifetimeAggregates(_ db: Database) throws -> LifetimeAggregates {
        let duration = "COALESCE(voiced_ms, audio_ms)"
        let qualifies = """
            words_final >= \(StatsEngine.minWPMWords) AND \(duration) >= \(StatsEngine.minWPMDurationMs)
            AND words_final * 60000.0 / \(duration) <= \(StatsEngine.maxPlausibleWPM)
            """
        let base = "FROM dictation WHERE words_final > 0 AND COALESCE(is_secure, 0) = 0"
        let days = try Row.fetchAll(
            db,
            sql: """
                SELECT local_day, COUNT(*) AS n, SUM(words_final) AS words,
                    SUM(CASE WHEN \(qualifies) THEN words_final END) AS rated_words,
                    SUM(CASE WHEN \(qualifies) THEN \(duration) END) AS rated_ms,
                    SUM(CASE WHEN \(duration) > 0 THEN words_final END) AS timed_words,
                    SUM(CASE WHEN \(duration) > 0 THEN \(duration) END) AS timed_ms
                \(base) GROUP BY local_day
                """
        ).map {
            StatsAggregates.Day(
                day: $0["local_day"], count: $0["n"], words: $0["words"], ratedWords: $0["rated_words"] ?? 0,
                ratedMs: $0["rated_ms"] ?? 0, timedWords: $0["timed_words"] ?? 0, timedMs: $0["timed_ms"] ?? 0)
        }
        // Earliest take wins a tie on both records.
        let best = try Row.fetchOne(
            db,
            sql: """
                SELECT local_day, words_final * 60000.0 / \(duration) AS rate \(base) AND \(qualifies)
                ORDER BY rate DESC, started_at ASC LIMIT 1
                """
        ).map { (rate: $0["rate"] as Double, day: $0["local_day"] as String) }
        let longest = try Row.fetchOne(
            db,
            sql: """
                SELECT local_day, words_final, \(duration) AS duration_ms \(base)
                ORDER BY words_final DESC, started_at ASC LIMIT 1
                """
        ).map { LongestDictation(words: $0["words_final"], durationMs: $0["duration_ms"], day: $0["local_day"]) }
        return LifetimeAggregates(days: days, bestWPM: best, longest: longest)
    }

    /// Today's takes and the hourly words of the last few days. Both walk the day index, so the cost doesn't grow with history.
    static func fetchTodayAggregates(_ db: Database, now: Date, timeZone: TimeZone) throws -> (hourly: [Int], takes: [TodayTake]) {
        let duration = "COALESCE(voiced_ms, audio_ms)"
        let base = "FROM dictation WHERE words_final > 0 AND COALESCE(is_secure, 0) = 0"
        var hourly = [Int](repeating: 0, count: StatsTimeline.hoursPerDay)
        var takes: [TodayTake] = []
        let today = Streaks.localDay(for: now, in: timeZone)
        if let t = Streaks.dayNumber(today) {
            let from = StatsEngine.dayString(t - (StatsTimeline.hourWindowDays - 1))
            for row in try Row.fetchAll(
                db,
                sql: """
                    SELECT ((CAST(started_at AS INTEGER) + utc_offset_s) % 86400 + 86400) % 86400 / 3600 AS hour,
                        SUM(words_final) AS words
                    \(base) AND local_day >= ? AND local_day <= ? GROUP BY hour
                    """, arguments: [from, today])
            {
                let hour: Int = row["hour"]
                if hourly.indices.contains(hour) { hourly[hour] = row["words"] }
            }
            // Takes with saved audio and no transcript count here too: they're the hollow needles.
            takes = try Row.fetchAll(
                db,
                sql: """
                    SELECT started_at, utc_offset_s, app_name, COALESCE(words_final, 0) AS words, \(duration) AS duration_ms
                    FROM dictation WHERE local_day = ? AND COALESCE(is_secure, 0) = 0
                        AND (words_final > 0 OR audio_path IS NOT NULL)
                    """, arguments: [today]
            ).map {
                let startedAt = Date(timeIntervalSince1970: $0["started_at"])
                return TodayTake(
                    startedAt: startedAt,
                    secondsIntoDay: StatsTimeline.secondsIntoDay(startedAt: startedAt, utcOffsetSeconds: $0["utc_offset_s"]),
                    words: $0["words"], durationMs: $0["duration_ms"], appName: $0["app_name"])
            }
        }
        return (hourly, takes)
    }

    static func fetchStatsAggregates(_ db: Database, now: Date, timeZone: TimeZone) throws -> StatsAggregates {
        let lifetime = try fetchLifetimeAggregates(db)
        let today = try fetchTodayAggregates(db, now: now, timeZone: timeZone)
        return StatsAggregates(days: lifetime.days, bestWPM: lifetime.bestWPM, longest: lifetime.longest, hourlyWords: today.hourly, todayTakes: today.takes)
    }

    /// What the lifetime aggregates depend on, read in one pass over the covering index. It moves only when a take gains or
    /// loses counted words, so the commits around it (a take starting, its capture) leave it alone and the lifetime
    /// aggregates aren't recomputed for them.
    static func fetchLifetimeSignature(_ db: Database) throws -> LifetimeSignature {
        let row = try Row.fetchOne(
            db,
            sql: """
                SELECT COUNT(*) AS n, TOTAL(words_final) AS words, TOTAL(COALESCE(voiced_ms, audio_ms)) AS ms,
                    TOTAL(started_at) AS started, TOTAL(CAST(REPLACE(local_day, '-', '') AS INTEGER)) AS days
                FROM dictation WHERE words_final > 0 AND COALESCE(is_secure, 0) = 0
                """)
        return LifetimeSignature(
            count: row?["n"] ?? 0, words: row?["words"] ?? 0, durationMs: row?["ms"] ?? 0,
            startedSum: row?["started"] ?? 0, daySum: row?["days"] ?? 0)
    }

    /// The last lifetime aggregates an observation built and the signature they were built for.
    final class LifetimeCache: Sendable {
        private let entry = Mutex<(signature: LifetimeSignature, aggregates: LifetimeAggregates)?>(nil)
        func value(for signature: LifetimeSignature) -> LifetimeAggregates? {
            entry.withLock { $0?.signature == signature ? $0?.aggregates : nil }
        }
        func store(_ aggregates: LifetimeAggregates, for signature: LifetimeSignature) {
            entry.withLock { $0 = (signature, aggregates) }
        }
    }

    struct LifetimeAggregates: Sendable {
        var days: [StatsAggregates.Day]
        var bestWPM: (rate: Double, day: String)?
        var longest: LongestDictation?
    }

    struct LifetimeSignature: Equatable, Sendable {
        var count: Int
        var words: Double
        var durationMs: Double
        var startedSum: Double
        var daySum: Double
    }

    /// Everything the Stats and Records pages show, computed in one read. Runs on the caller's thread; the pages call it
    /// off the main thread.
    public func statsSnapshot(
        now: Date, timeZone: TimeZone = .current,
        typingWPM: Double = StatsEngine.defaultTypingWPM
    ) throws -> StatsSnapshot {
        let aggregates = try pool.read { db in try Self.fetchStatsAggregates(db, now: now, timeZone: timeZone) }
        return StatsSnapshot.make(aggregates: aggregates, now: now, timeZone: timeZone, typingWPM: typingWPM)
    }

    /// Calls `onChange` on the main queue now and whenever the dictation table changes. The snapshot is computed on the
    /// database reader queue, so no statistics work happens on the main thread. Today's takes are re-read on every change,
    /// which is cheap. The lifetime aggregates are recomputed only when their signature moves, so the commits of a take
    /// that don't add counted words (its start, its capture) cost one covering-index pass instead of four scans. A write
    /// that leaves the numbers unchanged is not delivered.
    public func observeStats(
        typingWPM: Double = StatsEngine.defaultTypingWPM, timeZone: TimeZone = .current,
        now: @escaping @Sendable () -> Date = { Date() },
        onError: @escaping @Sendable (Error) -> Void,
        onChange: @escaping @Sendable (StatsSnapshot) -> Void
    ) -> TakesObservation {
        observeStats(
            typingWPM: typingWPM, timeZone: timeZone, now: now, lifetimeRecomputed: nil, onError: onError, onChange: onChange)
    }

    /// `lifetimeRecomputed` is called each time the lifetime aggregates are rebuilt, for tests.
    func observeStats(
        typingWPM: Double, timeZone: TimeZone, now: @escaping @Sendable () -> Date,
        lifetimeRecomputed: (@Sendable () -> Void)?,
        onError: @escaping @Sendable (Error) -> Void,
        onChange: @escaping @Sendable (StatsSnapshot) -> Void
    ) -> TakesObservation {
        let cache = LifetimeCache()
        let observation = ValueObservation.tracking { db in
            let instant = now()
            let signature = try Self.fetchLifetimeSignature(db)
            let lifetime: LifetimeAggregates
            if let hit = cache.value(for: signature) {
                lifetime = hit
            } else {
                lifetime = try Self.fetchLifetimeAggregates(db)
                cache.store(lifetime, for: signature)
                lifetimeRecomputed?()
            }
            let today = try Self.fetchTodayAggregates(db, now: instant, timeZone: timeZone)
            let aggregates = StatsAggregates(
                days: lifetime.days, bestWPM: lifetime.bestWPM, longest: lifetime.longest, hourlyWords: today.hourly,
                todayTakes: today.takes)
            return StatsSnapshot.make(aggregates: aggregates, now: instant, timeZone: timeZone, typingWPM: typingWPM)
        }.removeDuplicates()
        let cancellable = observation.start(in: pool, scheduling: .async(onQueue: .main), onError: onError, onChange: onChange)
        return TakesObservation(cancellable)
    }

    public func statsEngine(typingWPM: Double = StatsEngine.defaultTypingWPM) throws -> StatsEngine {
        StatsEngine(samples: try statsSamples(), typingWPM: typingWPM)
    }
}
