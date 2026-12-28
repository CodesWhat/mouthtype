import Foundation
import GRDB

extension TranscriptStore {
    /// Every non-secure take with final or before-cleanup text, newest first. The whole history is read, so call it off the main thread.
    public func exportableTakes() throws -> [ExportedTake] {
        try pool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT id, started_at, utc_offset_s, local_day, app_name, raw_text, final_text, imported_from FROM dictation
                    WHERE ((final_text IS NOT NULL AND TRIM(final_text) != '') OR (raw_text IS NOT NULL AND TRIM(raw_text) != ''))
                        AND COALESCE(is_secure, 0) = 0
                    ORDER BY started_at DESC, id DESC
                    """
            ).map {
                ExportedTake(
                    id: $0["id"], startedAt: Date(timeIntervalSince1970: $0["started_at"]), utcOffsetSeconds: $0["utc_offset_s"],
                    localDay: $0["local_day"], appName: $0["app_name"], rawText: $0["raw_text"], finalText: $0["final_text"] ?? "",
                    importedFrom: $0["imported_from"])
            }
        }
    }
}

/// One take as the history export carries it.
public struct ExportedTake: Sendable, Equatable {
    public var id: String
    public var startedAt: Date
    /// The zone offset the take was made in, so its time of day reads as it did then.
    public var utcOffsetSeconds: Int
    public var localDay: String
    public var appName: String?
    /// What the engine heard, before cleanup.
    public var rawText: String?
    /// Empty for a take interrupted before its final text was written; its before-cleanup text is all there is.
    public var finalText: String
    /// The app an imported take came from, as stored.
    public var importedFrom: String?

    public init(
        id: String, startedAt: Date, utcOffsetSeconds: Int, localDay: String, appName: String? = nil, rawText: String? = nil,
        finalText: String, importedFrom: String? = nil
    ) {
        self.id = id
        self.startedAt = startedAt
        self.utcOffsetSeconds = utcOffsetSeconds
        self.localDay = localDay
        self.appName = appName
        self.rawText = rawText
        self.finalText = finalText
        self.importedFrom = importedFrom
    }
}

/// The history export file: Markdown with a heading per day, newest first like Home.
public enum HistoryExport {
    /// Takes are expected newest first, as `exportableTakes()` returns them. They are grouped by their stored local day,
    /// days newest first, each take in the order given. Each shows its time and app, its text, and the text from before
    /// cleanup when that differs or when it is all there is. Text goes in a fenced block longer than any backtick run it
    /// contains, so it can't change the structure around it.
    public static func markdown(_ takes: [ExportedTake]) -> String {
        var lines = ["# Mouthtype history", ""]
        var days: [String: [ExportedTake]] = [:]
        for take in takes { days[take.localDay, default: []].append(take) }
        for day in days.keys.sorted(by: >) {
            lines += ["## \(day)", ""]
            for take in days[day] ?? [] {
                var heading = "### \(time(of: take))"
                if let app = take.appName, !app.isEmpty { heading += " · \(app)" }
                if let source = take.importedFrom { heading += " · \(HistoryImportSource.takeLabel(source))" }
                lines += [heading, ""]
                if !take.finalText.isEmpty { lines += fenced(take.finalText) + [""] }
                if let raw = take.rawText, !raw.isEmpty, raw != take.finalText {
                    lines += ["Before cleanup:", ""] + fenced(raw) + [""]
                }
            }
        }
        if takes.isEmpty { lines += ["No takes.", ""] }
        return lines.joined(separator: "\n")
    }

    private static func fenced(_ text: String) -> [String] {
        var longest = 0, run = 0
        for character in text {
            run = character == "`" ? run + 1 : 0
            longest = max(longest, run)
        }
        let fence = String(repeating: "`", count: max(3, longest + 1))
        return [fence, text, fence]
    }

    private static func time(of take: ExportedTake) -> String {
        let seconds = Int(take.startedAt.timeIntervalSince1970.rounded(.down)) + take.utcOffsetSeconds
        let ofDay = ((seconds % 86_400) + 86_400) % 86_400
        return String(format: "%02d:%02d", ofDay / 3_600, ofDay % 3_600 / 60)
    }
}
