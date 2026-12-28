import Foundation
import GRDB

extension TranscriptStore {
    /// The small facts the achievements need beyond the stats snapshot. Only counts, days and timings are read, never text, and
    /// takes from secure fields are left out of every figure. Runs on the caller's thread; the model calls it off the main thread.
    public func achievementExtras(calibrated: Bool) throws -> AchievementExtras {
        try pool.read { db in try Self.fetchAchievementExtras(db, calibrated: calibrated) }
    }

    static let achievementDuration = "COALESCE(voiced_ms, audio_ms)"
    static let achievementBase = "FROM dictation WHERE words_final > 0 AND COALESCE(is_secure, 0) = 0"
    /// The queries that scan every take. The `dictation_stats` index has to cover each of them.
    static let achievementAppsSQL = """
        SELECT app_name, MIN(local_day) AS first_day \(achievementBase) AND app_name IS NOT NULL AND app_name != ''
        GROUP BY app_name ORDER BY MIN(started_at)
        """
    static let achievementHandsFreeSQL = "SELECT COUNT(*) AS n, MIN(local_day) AS first_day \(achievementBase) AND mode = 'hands_free'"
    static let achievementNightOwlSQL = """
        SELECT MIN(local_day) \(achievementBase) AND words_final >= 20
        AND ((CAST(started_at AS INTEGER) + utc_offset_s) % 86400 + 86400) % 86400 < 14400
        """

    /// For each level, the first local day with a take whose `value` reached it, among the takes `filter` keeps. One scan.
    static func achievementFirstDaysSQL(levels: [Int], value: String, filter: String = "1") -> String {
        let columns = levels.map { "MIN(CASE WHEN \(value) >= \($0) THEN local_day END)" }.joined(separator: ", ")
        return "SELECT \(columns) \(achievementBase) AND \(filter)"
    }

    static var achievementLongestSQL: String {
        achievementFirstDaysSQL(levels: AchievementCatalog.longestWordLevels, value: "words_final")
    }

    /// The same takes `StatsEngine` rates.
    static var achievementWPMSQL: String {
        let duration = achievementDuration
        return achievementFirstDaysSQL(
            levels: AchievementCatalog.wpmLevels, value: "words_final * 60000.0 / \(duration)",
            filter: """
                words_final >= \(StatsEngine.minWPMWords) AND \(duration) >= \(StatsEngine.minWPMDurationMs)
                AND words_final * 60000.0 / \(duration) <= \(StatsEngine.maxPlausibleWPM)
                """)
    }

    static func fetchAchievementExtras(_ db: Database, calibrated: Bool) throws -> AchievementExtras {
        let duration = achievementDuration
        let base = achievementBase
        var extras = AchievementExtras(calibrated: calibrated)

        extras.days = try Row.fetchAll(
            db,
            sql: """
                SELECT local_day, COUNT(*) AS n, SUM(words_final) AS words,
                    SUM(CASE WHEN \(duration) > 0 THEN words_final END) AS timed_words,
                    SUM(CASE WHEN \(duration) > 0 THEN \(duration) END) AS timed_ms
                \(base) GROUP BY local_day ORDER BY local_day
                """
        ).compactMap { row in
            let day: String = row["local_day"]
            guard Streaks.dayNumber(day) != nil else { return nil }
            return AchievementExtras.Day(
                day: day, takes: row["n"], words: row["words"], timedWords: row["timed_words"] ?? 0, timedMs: row["timed_ms"] ?? 0)
        }

        // Apps in the order they first appeared.
        let apps = try Row.fetchAll(
            db,
            sql: achievementAppsSQL)
        extras.distinctApps = apps.count
        if apps.count >= 3 { extras.thirdAppDay = apps[2]["first_day"] }
        for level in AchievementCatalog.appLevels where apps.count >= level {
            extras.levelDays["apps:\(level)"] = apps[level - 1]["first_day"]
        }

        if let row = try Row.fetchOne(db, sql: achievementHandsFreeSQL) {
            extras.handsFreeCount = row["n"]
            extras.handsFreeFirstDay = row["first_day"]
        }
        for level in AchievementCatalog.handsFreeLevels where extras.handsFreeCount >= level {
            extras.levelDays["hands:\(level)"] = try String.fetchOne(
                db, sql: "SELECT local_day \(base) AND mode = 'hands_free' ORDER BY started_at LIMIT 1 OFFSET \(level - 1)")
        }

        let snippets = """
            FROM edit_op e JOIN dictation d ON d.id = e.dictation_id
            WHERE e.stage = 'snippet' AND COALESCE(d.is_secure, 0) = 0
            """
        extras.snippetCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) \(snippets)") ?? 0
        if extras.snippetCount >= 10 {
            extras.snippetTenthDay = try String.fetchOne(
                db, sql: "SELECT d.local_day \(snippets) ORDER BY d.started_at, e.id LIMIT 1 OFFSET 9")
        }
        for level in AchievementCatalog.snippetLevels where extras.snippetCount >= level {
            extras.levelDays["snippets:\(level)"] = try String.fetchOne(
                db, sql: "SELECT d.local_day \(snippets) ORDER BY d.started_at, e.id LIMIT 1 OFFSET \(level - 1)")
        }

        let remembered = """
            FROM correction c JOIN dictation d ON d.id = c.dictation_id
            WHERE c.kind = 'remember' AND c.accepted = 1 AND COALESCE(d.is_secure, 0) = 0
            """
        if let row = try Row.fetchOne(db, sql: "SELECT COUNT(*) AS n, MIN(d.local_day) AS first_day \(remembered)") {
            extras.rememberedCount = row["n"]
            extras.firstRememberedDay = row["first_day"]
        }
        for level in AchievementCatalog.spellingLevels where extras.rememberedCount >= level {
            extras.levelDays["spellings:\(level)"] = try String.fetchOne(
                db, sql: "SELECT d.local_day \(remembered) ORDER BY d.started_at, c.id LIMIT 1 OFFSET \(level - 1)")
        }

        for (trophy, levels, sql) in [
            ("longest", AchievementCatalog.longestWordLevels, achievementLongestSQL), ("wpm", AchievementCatalog.wpmLevels, achievementWPMSQL),
        ] {
            guard let row = try Row.fetchOne(db, sql: sql) else { continue }
            for (index, level) in levels.enumerated() { extras.levelDays["\(trophy):\(level)"] = row[index] }
        }

        // The stored offset gives the local time of day, so the hour follows the zone the take was made in.
        extras.nightOwlDay = try String.fetchOne(db, sql: achievementNightOwlSQL)

        if let row = try Row.fetchOne(
            db,
            sql: "SELECT local_day, \(duration) AS ms \(base) AND \(duration) > 0 ORDER BY ms DESC, started_at ASC LIMIT 1")
        {
            extras.longestDurationMs = row["ms"]
            extras.longestDurationDay = row["local_day"]
        }
        return extras
    }
}
