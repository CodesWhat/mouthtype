import Foundation
import Testing
@testable import MouthtypeCore

@Suite struct AudioRetentionMaintenanceTests {
    @Test func completedSnapshotExcludesNewTakesAndUnknownWavsAfterClockRollback() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-retention-race-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("store.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let now = Date()
        let policy = AudioRetentionPolicy()
        for index in 0..<64 {
            let id = "completed-\(index)"
            try store.begin(DictationStart(id: id))
            let entry = try archive.write(samples: [0.1, 0.2], id: id)
            let handle = try FileHandle(forWritingTo: entry.url)
            try handle.truncate(atOffset: UInt64(policy.maximumBytes / 64))
            try handle.close()
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(86_400)], ofItemAtPath: entry.url.path)
            try store.recordCapture(id, CaptureRecord(audioPath: entry.url.path))
            try store.recordInsertion(id, InsertionRecord(finalText: "Completed."))
        }
        let completed = try store.audioRetentionCandidateIDs()
        #expect(completed.count == 64)
        try store.begin(DictationStart(id: "new-take"))
        let active = try archive.write(samples: [0.1, 0.2], id: "new-take")
        try store.recordCapture("new-take", CaptureRecord(audioPath: active.url.path))
        let unknown = try archive.write(samples: [0.1, 0.2], id: "unknown")
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-365 * 86_400)], ofItemAtPath: unknown.url.path)
        let removed = try archive.purge(olderThan: policy.cutoff(at: now), maxTotalBytes: policy.maximumBytes, eligibleIDs: completed)
        #expect(removed.isEmpty)
        #expect(FileManager.default.fileExists(atPath: active.url.path))
        #expect(FileManager.default.fileExists(atPath: unknown.url.path))
        #expect(try store.dictation(id: "new-take")?.status == .recorded)
        // The old row-less file is past the grace and the age limit, so the sweep takes it; the active take stays.
        #expect(try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: policy, now: now) == ["unknown"])
        #expect(!FileManager.default.fileExists(atPath: unknown.url.path))
        #expect(try store.dictation(id: "new-take")?.audioPath == active.url.path)
    }

    @Test func audioWithNoRowIsKeptThroughTheGraceThenPrunedByAge() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-orphan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("store.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let now = Date()
        let policy = AudioRetentionPolicy(age: .days14)
        let fresh = try archive.write(samples: [0.1, 0.2], id: "fresh")
        let aged = try archive.write(samples: [0.1, 0.2], id: "aged")
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-20 * 86_400)], ofItemAtPath: aged.url.path)
        // Past the retention age but inside the recovery grace: still recoverable.
        #expect(try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: policy, now: now).isEmpty)
        #expect(FileManager.default.fileExists(atPath: aged.url.path))
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-(AudioArchive.recoveryGrace + 86_400))], ofItemAtPath: aged.url.path)
        #expect(try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: policy, now: now) == ["aged"])
        #expect(!FileManager.default.fileExists(atPath: aged.url.path))
        #expect(FileManager.default.fileExists(atPath: fresh.url.path))
    }

    @Test func pruningCompletedAudioClearsOnlyDeletedPointersAndKeepsTextAndTimings() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-retention-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("store.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let now = Date()
        for (id, days) in [("old", 30.0), ("recent", 1.0)] {
            try store.begin(DictationStart(id: id, startedAt: now.addingTimeInterval(-days * 86_400)))
            let audio = try archive.write(samples: [0.1, 0.2], id: id)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-days * 86_400)], ofItemAtPath: audio.url.path)
            try store.recordCapture(id, CaptureRecord(audioPath: audio.url.path, audioExpiresAt: now))
            try store.recordTranscription(
                id,
                TranscriptionRecord(
                    transcription: Transcription(text: "Keep café.", words: [WordTiming(word: "Keep", start: 0, end: 0.4, confidence: 1)], processingSeconds: 0.1, engineID: "fake"),
                    rawText: "Keep café."))
            try store.recordInsertion(id, InsertionRecord(finalText: "Keep café."))
        }
        let before = try #require(try store.dictation(id: "old"))
        let removed = try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: AudioRetentionPolicy(age: .days14), now: now)
        #expect(removed == ["old"])
        let after = try #require(try store.dictation(id: "old"))
        #expect(after.audioPath == nil && after.audioExpiresAt == nil)
        #expect(after.rawText == before.rawText && after.finalText == before.finalText && after.wordTimingsJson == before.wordTimingsJson)
        #expect(after.status == before.status && after.wordsFinal == before.wordsFinal)
        #expect(try store.dictation(id: "recent")?.audioPath != nil)
        #expect(FileManager.default.fileExists(atPath: archive.url(for: "recent").path))
    }

    @Test func aFailedRemovalStillClearsPointersForFilesAlreadyDeleted() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-retention-\(UUID().uuidString)")
        let store = try TranscriptStore(url: dir.appendingPathComponent("store.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let now = Date()
        var urls: [String: URL] = [:]
        for id in ["a", "b", "c"] {
            try store.begin(DictationStart(id: id, startedAt: now.addingTimeInterval(-30 * 86_400)))
            let audio = try archive.write(samples: [0.1, 0.2], id: id)
            urls[id] = audio.url
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-30 * 86_400)], ofItemAtPath: audio.url.path)
            try store.recordCapture(id, CaptureRecord(audioPath: audio.url.path, audioExpiresAt: now))
            try store.recordInsertion(id, InsertionRecord(finalText: "Done."))
        }
        let blocked = try #require(urls["b"])
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: blocked.path)
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: blocked.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let removed = try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: AudioRetentionPolicy(age: .days14), now: now)
        #expect(Set(removed) == ["a", "c"])
        #expect(try store.dictation(id: "a")?.audioPath == nil)
        #expect(try store.dictation(id: "c")?.audioPath == nil)
        #expect(try store.dictation(id: "b")?.audioPath == blocked.path)
        #expect(FileManager.default.fileExists(atPath: blocked.path))
    }

    @Test(arguments: [false, true])
    func recentUnfinishedAndFailedAudioSurvivesAndExpiredIsRemovedBeforeOrAfterStartupScan(scanFirst: Bool) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-retention-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("store.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let now = Date()
        // Under a 14-day setting, a take inside the recovery grace survives and one past it goes.
        let cases: [(id: String, status: DictationStatus, age: Double)] = [
            ("unfinished-recent", .recorded, 20), ("failed-recent", .failed, 20),
            ("unfinished-old", .recorded, 120), ("failed-old", .failed, 120),
        ]
        for (id, status, age) in cases {
            try store.begin(DictationStart(id: id, startedAt: now.addingTimeInterval(-60)))
            let audio = try archive.write(samples: [0.1, 0.2], id: id)
            try store.recordCapture(id, CaptureRecord(audioPath: audio.url.path))
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age * 86_400)], ofItemAtPath: audio.url.path)
            if status == .failed { try store.finish(id, status: .failed) }
        }
        if scanFirst { _ = try DictationRecovery.scan(store: store, archive: archive, now: now, launchedAt: now) }
        let removed = try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: AudioRetentionPolicy(age: .days14), now: now)
        #expect(Set(removed) == ["unfinished-old", "failed-old"])
        for id in ["unfinished-recent", "failed-recent"] {
            #expect(FileManager.default.fileExists(atPath: archive.url(for: id).path))
            #expect(try store.dictation(id: id)?.audioPath != nil)
        }
        for id in ["unfinished-old", "failed-old"] {
            #expect(!FileManager.default.fileExists(atPath: archive.url(for: id).path))
            #expect(try store.dictation(id: id)?.audioPath == nil)
        }
    }

    @Test func partialsSurviveInsideTheRecoveryGraceAndGoAfterIt() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-retention-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("store.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let now = Date()
        for (id, age) in [("fresh", 2.0), ("stale", 120.0)] {
            try store.begin(DictationStart(id: id, startedAt: now.addingTimeInterval(-age * 86_400)))
            try archive.appendPartial(samples: [0.1, 0.2], id: id)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age * 86_400)], ofItemAtPath: archive.partialURL(for: id).path)
        }
        try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: AudioRetentionPolicy(age: .days14), now: now)
        #expect(FileManager.default.fileExists(atPath: archive.partialURL(for: "fresh").path))
        #expect(!FileManager.default.fileExists(atPath: archive.partialURL(for: "stale").path))
    }

    @Test func deletingATakeWithTheArchiveRemovesItsAudioAndPartial() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-retention-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("store.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        try store.begin(DictationStart(id: "gone"))
        let audio = try archive.write(samples: [0.1, 0.2], id: "gone")
        try archive.appendPartial(samples: [0.1], id: "gone")
        try store.recordCapture("gone", CaptureRecord(audioPath: audio.url.path))
        try store.delete("gone", archive: archive)
        #expect(!FileManager.default.fileExists(atPath: archive.url(for: "gone").path))
        #expect(!FileManager.default.fileExists(atPath: archive.partialURL(for: "gone").path))
    }

    @Test func deletingATakeAlsoRemovesItsStoredAudioOutsideTheArchive() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-retention-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("store.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let moved = AudioArchive(supportDirectory: dir.appendingPathComponent("old"))
        try store.begin(DictationStart(id: "gone"))
        let audio = try moved.write(samples: [0.1], id: "gone")
        try store.recordCapture("gone", CaptureRecord(audioPath: audio.url.path))
        try store.delete("gone", archive: archive)
        #expect(!FileManager.default.fileExists(atPath: audio.url.path))
        #expect(try store.dictationIDs().isEmpty)
    }

    @Test func aDeleteThatCantRemoveTheAudioThrowsAndKeepsTheRow() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-retention-\(UUID().uuidString)")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.appendingPathComponent("audio").path)
            try? FileManager.default.removeItem(at: dir)
        }
        let store = try TranscriptStore(url: dir.appendingPathComponent("store.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        try store.begin(DictationStart(id: "stuck"))
        try archive.write(samples: [0.1], id: "stuck")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: archive.directory.path)
        #expect(throws: (any Error).self) { try store.delete("stuck", archive: archive) }
        #expect(try store.dictationIDs() == ["stuck"])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: archive.directory.path)
        try store.delete("stuck", archive: archive)
        #expect(try store.dictationIDs().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: archive.url(for: "stuck").path))
    }

    @Test func deletingATakeWithNoAudioOnDiskSucceeds() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-retention-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("store.sqlite"))
        try store.begin(DictationStart(id: "bare"))
        try store.delete("bare", archive: AudioArchive(supportDirectory: dir))
        #expect(try store.dictationIDs().isEmpty)
    }

    @Test func prunePutsStalePartialsThroughTheRetentionPolicy() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-retention-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("store.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let now = Date()
        try store.begin(DictationStart(id: "p", startedAt: now.addingTimeInterval(-120 * 86_400)))
        try archive.appendPartial(samples: [0.1, 0.2], id: "p")
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-120 * 86_400)], ofItemAtPath: archive.partialURL(for: "p").path)
        try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: AudioRetentionPolicy(age: .noAgeLimit), now: now)
        #expect(FileManager.default.fileExists(atPath: archive.partialURL(for: "p").path))
    }

    @Test func pruneLeavesPointersAloneWhenTheArchiveDirectoryIsMissing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-retention-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("store.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        try store.begin(DictationStart(id: "x"))
        try store.recordCapture("x", CaptureRecord(audioPath: archive.url(for: "x").path))
        try store.recordInsertion("x", InsertionRecord(finalText: "Hi."))
        #expect(archive.listedFileNames() == nil)
        try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: AudioRetentionPolicy(age: .days14), now: Date())
        #expect(try store.dictation(id: "x")?.audioPath != nil)
    }

    @Test func pruneRemovesAStalePartialWhoseRowIsGone() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-retention-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("store.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let now = Date()
        try archive.appendPartial(samples: [0.1, 0.2], id: "no-row")
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-400 * 86_400)], ofItemAtPath: archive.partialURL(for: "no-row").path)
        try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: AudioRetentionPolicy(age: .days14), now: now)
        #expect(!FileManager.default.fileExists(atPath: archive.partialURL(for: "no-row").path))
    }

    @Test func pruneLeavesPointersAloneWhenTheArchiveDirectoryIsEmpty() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-retention-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("store.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        try FileManager.default.createDirectory(at: archive.directory, withIntermediateDirectories: true)
        try store.begin(DictationStart(id: "x"))
        try store.recordCapture("x", CaptureRecord(audioPath: archive.url(for: "x").path))
        try store.recordInsertion("x", InsertionRecord(finalText: "Hi."))
        try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: AudioRetentionPolicy(age: .days14), now: Date())
        #expect(try store.dictation(id: "x")?.audioPath != nil)
    }

    @Test(arguments: [false, true])
    func pruneKeepsAnExistingRecordingOutsideTheCurrentArchive(purgesDuplicate: Bool) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-retention-relocated-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("store.sqlite"))
        let oldArchive = AudioArchive(supportDirectory: dir.appendingPathComponent("previous-location"))
        let archive = AudioArchive(supportDirectory: dir.appendingPathComponent("current-location"))
        let now = Date()
        let expires = now.addingTimeInterval(7 * 86_400)
        try store.begin(DictationStart(id: "relocated"))
        let audio = try oldArchive.write(samples: [0.1, 0.2], id: "relocated")
        try store.recordCapture("relocated", CaptureRecord(audioPath: audio.url.path, audioExpiresAt: expires))
        try store.recordInsertion("relocated", InsertionRecord(finalText: "Keep this recording."))
        _ = try archive.write(samples: [0.1, 0.2], id: "unrelated")
        if purgesDuplicate {
            let duplicate = try archive.write(samples: [0.1, 0.2], id: "relocated")
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-30 * 86_400)], ofItemAtPath: duplicate.url.path)
        }

        let removed = try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: AudioRetentionPolicy(age: .days14), now: now)
        #expect(removed == (purgesDuplicate ? ["relocated"] : []))
        #expect(!FileManager.default.fileExists(atPath: archive.url(for: "relocated").path))

        let row = try #require(try store.dictation(id: "relocated"))
        #expect(row.audioPath == audio.url.path)
        #expect(row.audioExpiresAt == expires.timeIntervalSince1970)
        #expect(FileManager.default.fileExists(atPath: audio.url.path))
    }

    @Test func pruneClearsPointersWhoseFileIsMissingButKeepsRelocatedOnes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-retention-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("store.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let now = Date()
        try store.begin(DictationStart(id: "lost"))
        let lost = try archive.write(samples: [0.1, 0.2], id: "lost")
        try store.recordCapture("lost", CaptureRecord(audioPath: lost.url.path, audioExpiresAt: now))
        try store.recordInsertion("lost", InsertionRecord(finalText: "Hi."))
        try FileManager.default.removeItem(at: lost.url)  // a crash after the delete, before the pointer was cleared
        try store.begin(DictationStart(id: "moved"))
        _ = try archive.write(samples: [0.1, 0.2], id: "moved")
        try store.recordCapture("moved", CaptureRecord(audioPath: "/Users/old-name/audio/moved.wav"))
        try store.recordInsertion("moved", InsertionRecord(finalText: "Hi."))
        try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: AudioRetentionPolicy(age: .days14), now: now)
        let row = try #require(try store.dictation(id: "lost"))
        #expect(row.audioPath == nil && row.audioExpiresAt == nil && row.finalText == "Hi.")
        #expect(try store.dictation(id: "moved")?.audioPath != nil)
    }
}

@Suite struct SecureAudioSweepTests {
    private func rig() throws -> (dir: URL, store: TranscriptStore, archive: AudioArchive) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-secure-sweep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, try TranscriptStore(url: dir.appendingPathComponent("store.sqlite")), AudioArchive(supportDirectory: dir))
    }

    @Test func removesASecureTakesWavWhenThePointerIsNull() throws {
        let (dir, store, archive) = try rig()
        defer { try? FileManager.default.removeItem(at: dir) }
        try store.begin(DictationStart(id: "sec", target: DictationTarget(isSecure: true)))
        try store.begin(DictationStart(id: "plain"))
        try archive.write(samples: [0.1, 0.2], id: "sec")
        try archive.write(samples: [0.1, 0.2], id: "plain")
        try store.recordCapture("plain", CaptureRecord(audioPath: archive.url(for: "plain").path))
        try store.recordInsertion("plain", InsertionRecord(finalText: "Plain."))
        _ = try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: .init(), now: Date())
        #expect(!FileManager.default.fileExists(atPath: archive.url(for: "sec").path))
        #expect(FileManager.default.fileExists(atPath: archive.url(for: "plain").path))
        #expect(try store.dictation(id: "plain")?.audioPath == archive.url(for: "plain").path)
    }

    @Test func removesAPartialWavForASecureId() throws {
        let (dir, store, archive) = try rig()
        defer { try? FileManager.default.removeItem(at: dir) }
        try store.begin(DictationStart(id: "sec", target: DictationTarget(isSecure: true)))
        try archive.appendPartial(samples: [Float](repeating: 0.2, count: 2000), id: "sec")
        try store.begin(DictationStart(id: "other"))
        try archive.appendPartial(samples: [Float](repeating: 0.2, count: 2000), id: "other")
        _ = try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: .init(), now: Date())
        #expect(!FileManager.default.fileExists(atPath: archive.partialURL(for: "sec").path))
        #expect(FileManager.default.fileExists(atPath: archive.partialURL(for: "other").path))
    }

    @Test func removesAStoredPathOutsideTheArchiveAndClearsItsPointer() throws {
        let (dir, store, archive) = try rig()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = dir.appendingPathComponent("old-location")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let file = old.appendingPathComponent("sec.wav")
        try Data([1, 2, 3]).write(to: file)
        try store.begin(DictationStart(id: "sec", target: DictationTarget(isSecure: true)))
        try store.recordCapture("sec", CaptureRecord(audioPath: file.path))
        _ = try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: .init(), now: Date())
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try store.dictation(id: "sec")?.audioPath == nil)
    }

    @Test func keepsThePointerWhenTheStoredFileCantBeDeleted() throws {
        let (dir, store, archive) = try rig()
        let old = dir.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let file = old.appendingPathComponent("sec.wav")
        try Data([1, 2, 3]).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: old.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: old.path)
            try? FileManager.default.removeItem(at: dir)
        }
        try store.begin(DictationStart(id: "sec", target: DictationTarget(isSecure: true)))
        try store.recordCapture("sec", CaptureRecord(audioPath: file.path))
        _ = try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: .init(), now: Date())
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(try store.dictation(id: "sec")?.audioPath == file.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: old.path)
        _ = try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: .init(), now: Date())
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try store.dictation(id: "sec")?.audioPath == nil)
    }
}
