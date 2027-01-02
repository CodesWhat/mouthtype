import Foundation
import os

/// A dictation a crash or quit cut off whose audio is still on disk.
public struct RecoverableDictation: Sendable, Equatable {
    public var id: String
    public var startedAt: Date
    public var audioURL: URL
    public var seconds: Double
    /// The audio is only the in-progress copy of a recording; no archived WAV was ever written.
    public var isPartial: Bool
    /// A finished take whose audio was kept. Recovering it re-transcribes the audio and offers the result, but never
    /// writes to or ends its row.
    public var isCompleted: Bool = false
    /// The audio has no history row (the store was missing, `begin` failed, or the database was replaced). Recovery
    /// transcribes it and offers the text; there is no row to write to or end.
    public var isOrphan: Bool = false
    /// BCP 47 code the take was transcribed in, when its row recorded one. Recovery uses it instead of today's setting.
    public var language: String?
    /// The Auto-detect candidates the take was recorded with when no single language was settled. Recovery transcribes
    /// with the same list; `language` wins when both are set.
    public var languageCandidates: [String] = []
    /// What the engine heard before cleanup, when the row stored it. Kept so a take that never finished can still be copied.
    public var rawText: String?
    /// The day stored with its row (`local_day`). Nil when there is no row.
    public var day: String?
}

/// What a launch found: the newest dictation worth offering and how many older ones were set aside.
public struct RecoveryScan: Sendable, Equatable {
    public var newest: RecoverableDictation?
    /// Recoverable rows kept without an automatic offer. Their audio stays available in Saved Recordings.
    public var olderCount: Int
    /// Rows with no audio left, ended as failed.
    public var lostCount: Int
}

public enum DictationRecovery {
    /// How far back a launch looks for a dictation to offer.
    public static let window: TimeInterval = 24 * 3600
    public static let interruptedMessage = "interrupted"
    private static let log = Logger(subsystem: "com.codeswhat.mouthtype", category: "recovery")

    public static func saved(
        store: TranscriptStore, archive: AudioArchive, launchedAt: Date
    ) throws -> [RecoverableDictation] {
        let rows = try store.savedRecordingCandidates(from: .distantPast, before: launchedAt)
            .compactMap { row -> RecoverableDictation? in
                guard let audio = audio(for: row, archive: archive) else { return nil }
                return RecoverableDictation(
                    id: row.id, startedAt: Date(timeIntervalSince1970: row.startedAt), audioURL: audio.url,
                    seconds: audio.seconds, isPartial: audio.url == archive.partialURL(for: row.id), language: row.language,
                    languageCandidates: splitCandidates(row.languageCandidates),
                    rawText: row.rawText.flatMap { $0.isEmpty ? nil : $0 }, day: row.localDay
                )
            }
        let orphans = try orphans(store: store, archive: archive, before: launchedAt)
        return (rows + orphans).sorted { $0.startedAt > $1.startedAt }
    }

    /// WAVs in the archive whose id has no row, older than `launchedAt` so a recording in progress is never listed. The
    /// file's modification time stands in for the start time. A finished WAV wins over its in-progress copy.
    public static func orphans(store: TranscriptStore, archive: AudioArchive, before launchedAt: Date) throws -> [RecoverableDictation] {
        guard let names = archive.listedFileNames(), !names.isEmpty else { return [] }
        var ids: [String] = []
        for name in names.sorted() where name.hasSuffix(".wav") {
            let isPartial = name.hasSuffix(".partial.wav")
            ids.append(String(name.dropLast(isPartial ? ".partial.wav".count : ".wav".count)))
        }
        // Only the ids the archive holds are looked up, not every id in the history.
        let known = try store.dictationIDs(among: ids)
        var found: [RecoverableDictation] = []
        var seen = Set<String>()
        for id in ids {
            guard !known.contains(id), !seen.contains(id) else { continue }
            let url = archive.url(for: id)
            let chosen = FileManager.default.fileExists(atPath: url.path) ? url : archive.partialURL(for: id)
            let attributes = try? FileManager.default.attributesOfItem(atPath: chosen.path)
            guard let size = attributes?[.size] as? Int, size > 44,
                let modified = attributes?[.modificationDate] as? Date, modified < launchedAt
            else { continue }
            seen.insert(id)
            found.append(
                RecoverableDictation(
                    id: id, startedAt: modified, audioURL: chosen, seconds: Double(size - 44) / Double(AudioArchive.sampleRate * 2),
                    isPartial: chosen == archive.partialURL(for: id), isOrphan: true))
        }
        return found
    }

    /// The kept audio of finished takes, from each row's own `audio_path`: the file must exist and be a valid
    /// WAV. Retention maintenance owns expiry under the current policy, so the expiry stamped at record time is not
    /// checked here. `audio_path` is stored absolute, so after an account rename or a migration it can point nowhere;
    /// with an `archive`, the take's file in the current archive directory is used instead. Rows without usable audio
    /// are skipped.
    public static func completed(rows: [TakeRecord], archive: AudioArchive? = nil) -> [RecoverableDictation] {
        rows.compactMap { row in
            guard let path = row.audioPath else { return nil }
            var candidates = [URL(fileURLWithPath: path)]
            if let archive { candidates.append(archive.url(for: row.id)) }
            for url in candidates {
                guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 44 else { continue }
                return RecoverableDictation(
                    id: row.id, startedAt: Date(timeIntervalSince1970: row.startedAt), audioURL: url,
                    seconds: Double(size - 44) / Double(AudioArchive.sampleRate * 2), isPartial: false, isCompleted: true,
                    language: row.language, languageCandidates: splitCandidates(row.languageCandidates), day: row.localDay
                )
            }
            return nil
        }
    }

    /// Drops the text and audio of password takes a crash or quit left unfinished, however old. Launch runs it as History
    /// opens, since it needs no speech model. There it ends no row, so what `scan` then offers is the same as if it hadn't
    /// run. `scan` runs it again with `ending`, which ends each row as interrupted.
    public static func scrubSecureTakes(
        store: TranscriptStore, archive: AudioArchive, launchedAt: Date, ending: Bool = false
    ) throws {
        // The scrub runs before the row ends, so a crash in between leaves it unfinished and the next one scrubs it again.
        // One row that can't be written doesn't keep the others, or ordinary takes, waiting. It stays unfinished for the
        // next launch to scrub; its audio goes either way, since a secure take keeps none.
        for row in try store.unfinished(from: .distantPast, before: launchedAt) where row.isSecure == true {
            do {
                try store.scrubSecureTake(row.id)
                if ending { try store.finish(row.id, status: .failed, errorMessage: interruptedMessage) }
            } catch {
                log.error("could not scrub secure row \(row.id, privacy: .public): \(String(describing: error), privacy: .public)")
            }
            archive.remove(id: row.id)
        }
    }

    /// Finds rows from the last `window` that began before `launchedAt` and never ended, and ends every one of them
    /// as failed ("interrupted") so no later launch offers it again. The audio stays on disk. A row's audio is its
    /// archived WAV, or failing that the in-progress copy a recording leaves. Newer ended activity suppresses the
    /// automatic offer without removing any saved audio.
    public static func scan(
        store: TranscriptStore, archive: AudioArchive, now: Date, launchedAt: Date, window: TimeInterval = window
    ) throws -> RecoveryScan {
        let latestTerminalStart = try store.latestTerminalStartedAt()
        // A take meant for a password field is never offered back: its text and audio go instead.
        try scrubSecureTakes(store: store, archive: archive, launchedAt: launchedAt, ending: true)
        let rows = try store.unfinished(from: now.addingTimeInterval(-window), before: launchedAt)
        var recoverable: [RecoverableDictation] = []
        var lost = 0
        for row in rows where row.isSecure != true {
            try store.finish(row.id, status: .failed, errorMessage: interruptedMessage)
            guard let audio = audio(for: row, archive: archive) else {
                lost += 1
                continue
            }
            recoverable.append(
                RecoverableDictation(
                    id: row.id, startedAt: Date(timeIntervalSince1970: row.startedAt), audioURL: audio.url,
                    seconds: audio.seconds, isPartial: audio.url == archive.partialURL(for: row.id), language: row.language,
                    languageCandidates: splitCandidates(row.languageCandidates)
                ))
        }
        var newest = recoverable.first
        if let latestTerminalStart, let candidate = newest, latestTerminalStart > candidate.startedAt { newest = nil }
        return RecoveryScan(newest: newest, olderCount: recoverable.count - (newest == nil ? 0 : 1), lostCount: lost)
    }

    private static func splitCandidates(_ stored: String?) -> [String] {
        stored.map { $0.split(separator: ",").map(String.init) } ?? []
    }

    private static func audio(for row: DictationRecord, archive: AudioArchive) -> (url: URL, seconds: Double)? {
        var candidates: [URL] = []
        if let path = row.audioPath { candidates.append(URL(fileURLWithPath: path)) }
        candidates.append(archive.url(for: row.id))
        candidates.append(archive.partialURL(for: row.id))
        for url in candidates {
            guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 44 else { continue }
            return (url, Double(size - 44) / Double(AudioArchive.sampleRate * 2))
        }
        return nil
    }
}
