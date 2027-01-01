import AppKit
import Foundation
import GRDB
import Observation
import Testing
@testable import MouthtypeCore
@testable import MouthtypeMac

@MainActor @Observable final class RecoverGate { var open = true }

@MainActor private final class CountingPlayer: HistoryAudioPlaying {
    var played = 0
    func play(_ url: URL, finished: @escaping @MainActor (Bool) -> Void) throws { played += 1 }
    func stop() {}
}

@MainActor @Suite struct HomeLogModelTests {
    @Test func searchReachesBeyondRecentTakesAndDoesNotAttachUnrelatedAudio() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = try dictate(store, minutes: 0, text: "older café agenda", app: "Notes")
        for n in 1...55 { try dictate(store, minutes: Double(n), text: "recent take") }
        let model = HomeLogModel(store: store, observing: false)
        model.query = "cafe age"
        await model.reload()
        model.attach([recording("unrelated", minutes: 60), recording(old, minutes: 0)])
        #expect(model.takes.map(\.id) == [old])
        #expect(model.takes.first?.recoverable?.id == old)
        model.query = "no matches"
        await model.reload()
        #expect(model.takes.isEmpty)
        model.query = ""
        await model.reload()
        #expect(model.takes.count == HomeLogModel.limit)
    }

    @Test func searchObservationFollowsTheCurrentQuery() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try dictate(store, minutes: 1, text: "planning agenda")
        try dictate(store, minutes: 2, text: "shopping list")
        let model = HomeLogModel(store: store)
        model.query = "agenda"
        await waitUntil { model.takes.map(\.text) == ["planning agenda"] }
        #expect(model.takes.map(\.text) == ["planning agenda"])
        model.query = "shopping"
        await waitUntil { model.takes.map(\.text) == ["shopping list"] }
        #expect(model.takes.map(\.text) == ["shopping list"])
        try dictate(store, minutes: 3, text: "shopping tomorrow")
        await waitUntil { model.takes.count == 2 }
        #expect(model.takes.map(\.text) == ["shopping tomorrow", "shopping list"])
        model.deactivate()
    }

    @Test func typingIsDebouncedAndClearingIsImmediate() async throws {
        let model = HomeLogModel(store: nil, observing: false)
        model.searchDebounce = .milliseconds(80)
        model.searchText = "a"
        model.searchText = "ag"
        model.searchText = "age"
        #expect(model.query.isEmpty)
        await waitUntil { model.query == "age" }
        #expect(model.query == "age")
        model.searchText = "agen"
        model.searchText = ""
        #expect(model.query.isEmpty)
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.query.isEmpty)
    }

    private let base = Date(timeIntervalSince1970: 1_791_806_400)

    private func makeStore() throws -> (TranscriptStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-home-\(UUID().uuidString)")
        return (try TranscriptStore(url: dir.appendingPathComponent("mouthtype.sqlite")), dir)
    }

    @discardableResult
    private func dictate(_ store: TranscriptStore, minutes: Double, text: String, app: String? = nil, secure: Bool = false) throws -> String {
        let id = try store.begin(
            DictationStart(
                startedAt: base.addingTimeInterval(minutes * 60), target: DictationTarget(appName: app, isSecure: secure ? true : nil)))
        try store.recordInsertion(id, InsertionRecord(finalText: text))
        return id
    }

    private func recording(_ id: String, minutes: Double) -> RecoverableDictation {
        RecoverableDictation(
            id: id, startedAt: base.addingTimeInterval(minutes * 60),
            audioURL: URL(fileURLWithPath: "/tmp/\(id).wav"), seconds: 4, isPartial: false)
    }

    private var rerunOptions: TakeRerunOptions {
        TakeRerunOptions(tone: .casual, level: .basic, language: .english, modelID: DictationLanguageRequest.english.speechEngineID)
    }

    @Test func missingAudioNeverStartsRerunOrChangesOriginal() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try dictate(store, minutes: 1, text: "Original")
        let home = HomeLogModel(store: store, observing: false)
        home.rerunAudio = { _, _ in
            Issue.record("No recording to process"); return "Unexpected"
        }
        await home.loadText()
        await #expect(throws: HomeLogModel.RerunError.noAudio) { try await home.rerun(id, options: rerunOptions) }
        #expect(home.takes.first?.text == "Original")
        #expect(home.takes.first?.rerunText == nil)
        #expect(home.rerunningID == nil)
    }

    @Test func rerunRetainsBothCopiesAndSurvivesAudioExpiry() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try dictate(store, minutes: 1, text: "Original")
        var copies: [String] = []
        let home = HomeLogModel(store: store, copy: { copies.append($0) }, observing: false)
        await home.loadText()
        var audio = recording(id, minutes: 1)
        audio.isCompleted = true
        home.attach([audio])
        let requested = rerunOptions
        home.rerunAudio = { item, options in
            #expect(item.id == id)
            #expect(options == requested)
            return "Alternative"
        }
        try await home.rerun(id, options: requested)
        #expect(home.takes.first?.rerunText == "Alternative")
        home.rerunAudio = { _, _ in "Another result" }
        try await home.rerun(id, options: requested)
        #expect(home.takes.first?.rerunText == "Another result")
        home.attach([])
        await home.loadText()
        let take = try #require(home.takes.first)
        #expect(home.takes.count == 1)
        #expect(take.text == "Original")
        #expect(take.rerunText == "Another result")
        home.copy(take)
        home.copyRerun(take)
        #expect(copies == ["Original", "Another result"])
        await #expect(throws: HomeLogModel.RerunError.noAudio) { try await home.rerun(id, options: requested) }
        #expect(await home.clearHistory())
        home.copyRerun(take)
        #expect(copies.count == 2)
    }

    @Test func deletedTakeCannotComeBackWhenRerunFinishes() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try dictate(store, minutes: 1, text: "Original")
        let home = HomeLogModel(store: store, observing: false)
        await home.loadText()
        var audio = recording(id, minutes: 1)
        audio.isCompleted = true
        home.attach([audio])
        home.rerunAudio = { _, _ in
            try store.delete(id)
            return "Late result"
        }
        await #expect(throws: HomeLogModel.RerunError.changed) { try await home.rerun(id, options: rerunOptions) }
        #expect(home.rerunningID == nil)
        #expect(try store.recentTakes(limit: 1).isEmpty)
    }

    @Test func takesAreNewestFirstAndSkipSecureAndBlankRows() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try dictate(store, minutes: 1, text: "first")
        try dictate(store, minutes: 3, text: "third", app: "Notes")
        try dictate(store, minutes: 2, text: "   ")
        try dictate(store, minutes: 4, text: "password", secure: true)
        try dictate(store, minutes: 5, text: "fifth")
        let model = HomeLogModel(store: store)
        await model.loadText()
        #expect(model.takes.map(\.text) == ["fifth", "third", "first"])
        #expect(model.takes[1].appName == "Notes")
        #expect(model.error == nil)
    }

    @Test func longTextIsKeptWhole() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let long = Array(repeating: "a long dictated sentence that keeps going", count: 40).joined(separator: " ")
        try dictate(store, minutes: 1, text: long)
        let model = HomeLogModel(store: store)
        await model.loadText()
        #expect(model.takes.first?.text == long)
    }

    @Test func logIsCappedAtTheLimit() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        for index in 0..<(HomeLogModel.limit + 5) { try dictate(store, minutes: Double(index), text: "take \(index)") }
        let model = HomeLogModel(store: store)
        await model.loadText()
        #expect(model.takes.count == HomeLogModel.limit)
        #expect(model.takes.first?.text == "take \(HomeLogModel.limit + 4)")
    }

    @Test func missingStoreReportsUnavailable() async {
        let model = HomeLogModel(store: nil)
        await model.loadText()
        #expect(model.takes.isEmpty)
        #expect(model.error == "Recent takes are unavailable.")
    }

    @Test func savedAudioJoinsItsTakeAndTextlessRecordingsBecomeTakes() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let kept = try dictate(store, minutes: 1, text: "has audio")
        try dictate(store, minutes: 2, text: "no audio")
        let first = recording(kept, minutes: 1)
        let second = recording("lost-take", minutes: 3)
        let model = HomeLogModel(store: store, saved: { [first, second] in [first, second] })
        await model.reload()
        #expect(model.takes.map(\.text) == [nil, "no audio", "has audio"])
        #expect(model.takes[0].recoverable?.id == "lost-take")
        #expect(model.takes[1].recoverable == nil)
        #expect(model.takes[2].recoverable?.id == kept)
    }

    @Test func savedAudioFailureStillShowsTheText() async throws {
        struct Boom: Error {}
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try dictate(store, minutes: 1, text: "still here")
        let model = HomeLogModel(store: store, saved: { throw Boom() })
        await model.reload()
        #expect(model.takes.map(\.text) == ["still here"])
    }

    @Test func copyAndRecoverRouteToTheirActions() {
        var copied: [String] = []
        var recovered: [String] = []
        let allowed = TestCell(true)
        let model = HomeLogModel(canRecover: { allowed.value }, recover: { recovered.append($0.id) }, copy: { copied.append($0) })
        let withAudio = HomeTake(id: "a", startedAt: base, text: "hello there", appName: nil, recoverable: recording("a", minutes: 0))
        let textOnly = HomeTake(id: "b", startedAt: base, text: "text only", appName: nil, recoverable: nil)
        let audioOnly = HomeTake(id: "c", startedAt: base, text: nil, appName: nil, recoverable: recording("c", minutes: 0))
        model.copy(withAudio)
        model.copy(audioOnly)
        #expect(copied == ["hello there"] && model.lastCopiedID == "a")
        model.recover(withAudio)
        model.recover(textOnly)
        model.recover(audioOnly)
        #expect(recovered == ["a", "c"])
        allowed.value = false
        model.recover(withAudio)
        #expect(recovered == ["a", "c"])
    }

    @Test func deleteRemovesTheRowAndItsAudioAndPasteLastForgetsIt() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let keep = try dictate(store, minutes: 1, text: "keep this")
        let gone = try dictate(store, minutes: 2, text: "delete this")
        let archive = AudioArchive(supportDirectory: dir)
        try archive.write(samples: [0.1, 0.2], id: gone)
        #expect(FileManager.default.fileExists(atPath: archive.url(for: gone).path))
        let inserter = TextInserter(syntheticStamp: 0, inputGeneration: { nil })
        try inserter.restoreLast(from: store)
        #expect(inserter.lastDelivered == "delete this")
        let model = HomeLogModel(store: store, copy: { _ in }, observing: false)
        model.archive = archive
        model.afterDelete = { id in inserter.forgetLast(from: store, deleted: id) }
        await model.reload()
        model.copy(try #require(model.takes.first))
        #expect(model.lastCopiedID == gone)
        let removed = await model.delete(gone)
        #expect(removed)
        #expect(model.takes.map(\.id) == [keep])
        #expect(model.lastCopiedID == nil)
        #expect(!FileManager.default.fileExists(atPath: archive.url(for: gone).path))
        #expect(try store.recentTakes(limit: 10).map(\.id) == [keep])
        #expect(inserter.lastDelivered == "keep this")
        inserter.forgetLast(from: nil)
        #expect(inserter.lastDelivered == nil)
    }

    @Test func deleteSelectedRemovesOnlyVisibleSelectedTakesAndTheirAudio() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try dictate(store, minutes: 1, text: "visible first")
        let second = try dictate(store, minutes: 2, text: "visible second")
        let unselected = try dictate(store, minutes: 3, text: "visible unselected")
        let hidden = try dictate(store, minutes: 4, text: "hidden")
        let archive = AudioArchive(supportDirectory: dir)
        for id in [first, second, unselected, hidden] {
            try archive.write(samples: [0.1], id: id)
        }
        let model = HomeLogModel(store: store, observing: false)
        model.archive = archive
        model.query = "visible"
        await model.reload()
        #expect(!model.takes.contains { $0.id == hidden })

        let removed = await model.deleteSelected([first, second, hidden])

        #expect(removed == [first, second])
        #expect(model.takes.map(\.id) == [unselected])
        #expect(model.deleteError == nil)
        #expect(try store.recentTakes(limit: 10).map(\.id) == [hidden, unselected])
        for id in [first, second] {
            #expect(!FileManager.default.fileExists(atPath: archive.url(for: id).path))
        }
        for id in [unselected, hidden] {
            #expect(FileManager.default.fileExists(atPath: archive.url(for: id).path))
        }
    }

    @Test func deleteSelectedRetainsBusyTakesAndReportsFailureEvenWhenOtherDeletesSucceed() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let removable = try dictate(store, minutes: 1, text: "remove")
        let inserting = try dictate(store, minutes: 2, text: "inserting")
        let recovering = try dictate(store, minutes: 3, text: "recovering")
        let model = HomeLogModel(store: store, observing: false)
        model.isRecovering = { $0 == recovering }
        model.isInserting = { $0 == inserting }
        var callbacks: [String] = []
        model.afterDelete = { callbacks.append($0) }
        await model.reload()

        let removed = await model.deleteSelected([removable, inserting, recovering])

        #expect(removed == [removable])
        #expect(callbacks == [removable])
        #expect(model.deleteError?.contains("2 selected takes weren’t deleted") == true)
        #expect(model.takes.map(\.id) == [recovering, inserting])
        #expect(!model.isDeletingSelection)

        model.isRecovering = { _ in false }
        model.isInserting = { _ in false }
        let retried = await model.deleteSelected([inserting, recovering])
        #expect(retried == [inserting, recovering])
        #expect(model.takes.isEmpty)
        #expect(model.deleteError == nil)
    }

    @Test func clearHistoryEmptiesTheListRemovesAudioKeepsStatsAndForgetsPasteLast() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try dictate(store, minutes: 1, text: "one two three")
        let second = try dictate(store, minutes: 2, text: "four five")
        let archive = AudioArchive(supportDirectory: dir)
        try archive.write(samples: [0.1], id: first)
        try archive.write(samples: [0.2], id: second)
        let statsBefore = try store.stats(now: base, timeZone: TimeZone(identifier: "UTC")!)
        let inserter = TextInserter(syntheticStamp: 0, inputGeneration: { nil })
        try inserter.restoreLast(from: store)
        let model = HomeLogModel(store: store, observing: false)
        model.archive = archive
        var cleared = 0
        model.afterClear = {
            cleared += 1
            inserter.forgetLast(from: store)
        }
        await model.reload()
        #expect(model.takes.count == 2)
        #expect(await model.clearHistory())
        #expect(model.takes.isEmpty && model.clearError == nil && cleared == 1)
        #expect(try store.recentTakes(limit: 10).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: archive.url(for: first).path))
        #expect(!FileManager.default.fileExists(atPath: archive.url(for: second).path))
        #expect(try store.stats(now: base, timeZone: TimeZone(identifier: "UTC")!) == statsBefore)
        #expect(inserter.lastDelivered == nil)
    }

    @Test func clearHistoryReportsItsWholeSpanSoNothingStartsInTheGap() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try dictate(store, minutes: 1, text: "one two")
        let model = HomeLogModel(store: store, observing: false)
        var states: [Bool] = []
        model.clearingChanged = { states.append($0) }
        await model.reload()
        #expect(await model.clearHistory())
        #expect(states == [true, false])
        model.canClear = { false }
        #expect(await model.clearHistory() == false)
        #expect(states == [true, false])
    }

    @Test func clearHistoryIsRefusedWhileADictationIsRunning() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try dictate(store, minutes: 1, text: "keep me")
        let model = HomeLogModel(store: store, observing: false)
        model.canClear = { false }
        await model.reload()
        #expect(await model.clearHistory() == false)
        #expect(model.clearError != nil)
        #expect(model.takes.count == 1)
        #expect(try store.recentTakes(limit: 10).count == 1)
    }

    private func exportableStore() throws -> (TranscriptStore, URL, secure: String) {
        let (store, dir) = try makeStore()
        let utc = TimeZone(identifier: "UTC")!
        func take(_ minutes: Double, raw: String, final: String, app: String?) throws -> String {
            let id = try store.begin(
                DictationStart(startedAt: base.addingTimeInterval(minutes * 60), timeZone: utc, target: DictationTarget(appName: app)))
            try store.recordTranscription(
                id, TranscriptionRecord(transcription: Transcription(text: raw, processingSeconds: 0.1, engineID: "test"), rawText: raw))
            try store.recordInsertion(id, InsertionRecord(finalText: final))
            return id
        }
        _ = try take(0, raw: "um hello there", final: "Hello there.", app: "Notes")
        _ = try take(1, raw: "same words", final: "same words", app: nil)
        _ = try take(24 * 60 + 5, raw: "next day raw", final: "Next day.", app: "Mail")
        let secure = try store.begin(DictationStart(startedAt: base.addingTimeInterval(120), timeZone: utc))
        try store.finishSecureTake(secure, InsertionRecord(finalText: "", target: DictationTarget(isSecure: true)))
        let failed = try store.begin(DictationStart(startedAt: base.addingTimeInterval(180), timeZone: utc))
        try store.finish(failed, status: .failed, errorMessage: "engine not ready")
        return (store, dir, secure)
    }

    @Test func exportIsMarkdownByDayWithBeforeCleanupTextAndNoSecureOrEmptyTakes() async throws {
        let (store, dir, _) = try exportableStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = HomeLogModel(store: store, observing: false)
        let file = dir.appendingPathComponent("export.md")
        #expect(await model.exportHistory(to: file))
        let markdown = try String(contentsOf: file, encoding: .utf8)
        #expect(
            markdown == """
                # Mouthtype history

                ## 2026-10-13

                ### 12:05 · Mail

                ```
                Next day.
                ```

                Before cleanup:

                ```
                next day raw
                ```

                ## 2026-10-12

                ### 12:01

                ```
                same words
                ```

                ### 12:00 · Notes

                ```
                Hello there.
                ```

                Before cleanup:

                ```
                um hello there
                ```

                """)
    }

    @Test func exportWritesTheFileAndSkipsClearedHistory() async throws {
        let (store, dir, _) = try exportableStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = HomeLogModel(store: store, observing: false)
        let file = dir.appendingPathComponent("export.md")
        #expect(await model.exportHistory(to: file))
        let written = try String(contentsOf: file, encoding: .utf8)
        #expect(written.contains("Hello there.") && written.contains("um hello there") && model.exportError == nil)
        #expect(await model.clearHistory())
        #expect(await model.exportHistory(to: file))
        #expect(try String(contentsOf: file, encoding: .utf8) == "# Mouthtype history\n\nNo takes.\n")
        let missing = dir.appendingPathComponent("no/such/folder/export.md")
        #expect(await model.exportHistory(to: missing) == false)
        #expect(model.exportError != nil)
    }

    @Test func aTakeBeingDeletedRefusesPlayAndRecoverUntilTheDeleteSettles() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try dictate(store, minutes: 1, text: "going away")
        var recovered: [String] = []
        let model = HomeLogModel(store: store, recover: { recovered.append($0.id) }, observing: false)
        let player = CountingPlayer()
        model.audioPlayer = player
        await model.reload()
        let take = HomeTake(id: id, startedAt: base, text: "going away", appName: nil, recoverable: recording(id, minutes: 1))
        let deleting = Task { @MainActor in await model.delete(id) }
        // The delete has started and is waiting on the store; nothing below can see it finish first.
        await Task.yield()
        model.togglePlayback(take)
        model.recover(take)
        #expect(player.played == 0 && model.playingID == nil)
        #expect(recovered.isEmpty)
        #expect(await deleting.value)
        #expect(model.takes.isEmpty)
    }

    @Test func deleteIsRefusedWhileThatTakesAudioIsBeingInsertedAndOtherwiseDropsItsPendingCardFirst() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let busy = try dictate(store, minutes: 1, text: "being inserted")
        let idle = try dictate(store, minutes: 2, text: "waiting on a card")
        let model = HomeLogModel(store: store, observing: false)
        var dropped: [String] = []
        model.isInserting = { $0 == busy }
        model.beforeDelete = { id in
            dropped.append(id)
            // The row is still there when the card is invalidated, so nothing can insert in between.
            #expect((try? store.recentTakes(limit: 10).map(\.id))?.contains(id) == true)
        }
        await model.reload()

        #expect(await model.delete(busy) == false)
        #expect(model.deleteError == "This take is being inserted. Try again when it finishes.")
        #expect(dropped.isEmpty)
        #expect(try store.recentTakes(limit: 10).map(\.id).contains(busy))

        #expect(await model.delete(idle))
        #expect(dropped == [idle])
        #expect(model.deleteError == nil)
        #expect(try store.recentTakes(limit: 10).map(\.id) == [busy])
    }

    @Test func aDeleteThatFailsTellsTheOwnerSoItCanLiftTheCardSuppression() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try dictate(store, minutes: 1, text: "stays")
        let archive = AudioArchive(supportDirectory: dir)
        try archive.write(samples: [0.1, 0.2], id: id)
        let model = HomeLogModel(store: store, observing: false)
        model.archive = archive
        var announced: [String] = [], failed: [String] = []
        model.beforeDelete = { announced.append($0) }
        model.deleteFailed = { failed.append($0) }
        await model.reload()
        // The audio can't be removed from a read-only folder, so the delete throws before the row goes.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: archive.directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: archive.directory.path) }
        #expect(await model.delete(id) == false)
        #expect(announced == [id] && failed == [id])
        #expect(model.deleteError != nil)
        #expect(try store.recentTakes(limit: 10).map(\.id) == [id])
    }

    @Test func aReadStartedBeforeALoadOlderCantReplaceTheLongerList() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        for index in 0..<120 { try dictate(store, minutes: Double(index), text: "take \(index)") }
        let model = HomeLogModel(store: store, observing: false)
        await model.loadText()
        #expect(model.takes.count == 50 && model.hasMore)
        let stale = FetchProbe()
        defer { stale.release() }
        model.fetchRecent = { store, limit in
            let rows = try store.recentTakes(limit: limit)
            if limit == 51 { stale.hold() }
            return rows
        }
        let reading = Task { @MainActor in await model.loadText() }
        await pollUntil { stale.started }
        try #require(stale.started, "the read never started")
        model.loadOlder()
        await model.loadText()
        #expect(model.takes.count == 100 && model.hasMore)
        stale.release()
        await reading.value
        #expect(model.takes.count == 100 && model.hasMore)
    }

    @Test func aSavedRecordingKeepsItsStoredTextFromBeforeCleanup() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try store.begin(DictationStart(startedAt: base, target: DictationTarget()))
        try store.recordTranscription(
            id, TranscriptionRecord(transcription: Transcription(text: "um raw words", processingSeconds: 0.1, engineID: "test"), rawText: "um raw words"))
        let model = HomeLogModel(store: store, observing: false)
        await model.reload()
        var saved = recording(id, minutes: 0)
        saved.rawText = try #require(try store.savedRecordingCandidates(from: .distantPast, before: Date()).first?.rawText)
        model.attach([saved])
        let take = try #require(model.takes.first)
        #expect(take.id == id && take.text == nil && take.rawText == "um raw words")
    }

    @Test func textThatExpiresWhileHomeIsOpenIsNeitherKeptNorCopied() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try store.begin(DictationStart(startedAt: base, target: DictationTarget()))
        try store.recordTranscription(
            id, TranscriptionRecord(transcription: Transcription(text: "um raw words", processingSeconds: 0.1, engineID: "test"), rawText: "um raw words"))
        try store.finish(id, status: .failed)
        let audio = recording(id, minutes: 0)
        let holdNext = TestCell(false), holding = TestCell(false), released = TestCell(false), returned = TestCell(false)
        var copied: [String] = []
        // What the real scan does: reads the row's text, then takes a while to return it.
        let model = HomeLogModel(
            store: store,
            saved: {
                var found = audio
                found.rawText = try store.dictation(id: id)?.rawText
                guard holdNext.value else { return [found] }
                holdNext.value = false
                holding.value = true
                while !released.value { await Task.yield() }
                returned.value = true
                return [found]
            }, copy: { copied.append($0) }, observing: false)
        watchSaved(model, store: store)
        let purges = NotificationCenter()
        model.purgeCenter = purges
        model.activate()
        await waitUntil { model.takes.first?.rawText == "um raw words" && model.savedObservationSettled }
        let drawn = try #require(model.takes.first)
        holdNext.value = true
        purges.post(name: .savedRecordingsMayHaveChanged, object: nil)
        await waitUntil { holding.value }

        try store.pruneText(olderThan: base.addingTimeInterval(1_000))
        await waitUntil { model.takes.first?.rawText == nil }
        #expect(!model.copyRaw(drawn))
        #expect(copied.isEmpty, "copied \(copied) after it expired")
        released.value = true
        await waitUntil { returned.value }
        for _ in 0..<50 { await Task.yield() }
        #expect(model.takes.map(\.id) == [id])
        #expect(model.takes.first?.rawText == nil && model.takes.first?.recoverable?.rawText == nil)
        model.deactivate()
    }

    /// No observation here, so only the read at copy time can know.
    @Test func copyingReadsTheTextAgain() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try store.begin(DictationStart(startedAt: base))
        try store.recordTranscription(
            id, TranscriptionRecord(transcription: Transcription(text: "um words", processingSeconds: 0.1, engineID: "test"), rawText: "um words"))
        try store.recordInsertion(id, InsertionRecord(finalText: "Words."))
        #expect(try store.saveRerun(id: id, original: "Words.", text: "Other words."))
        var copied: [String] = []
        let model = HomeLogModel(store: store, copy: { copied.append($0) }, observing: false)
        await model.loadText()
        let take = try #require(model.takes.first)
        model.copy(take)
        model.copyRaw(take)
        model.copyRerun(take)
        #expect(copied == ["Words.", "um words", "Other words."])
        try store.pruneText(olderThan: base.addingTimeInterval(1_000))
        model.delay = { _ in }
        await waitUntil { model.lastCopiedID == nil }
        #expect(!model.copy(take))
        #expect(model.takes.isEmpty, "the row still offers Copy")
        #expect(!model.copyRaw(take))
        #expect(!model.copyRerun(take))
        #expect(copied.count == 3 && model.lastCopiedID == nil, "copied \(copied.dropFirst(3)) after it expired")
    }

    @Test func aRerunReplacedSinceItWasDrawnIsNotCopied() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try dictate(store, minutes: 1, text: "Words.")
        #expect(try store.saveRerun(id: id, original: "Words.", text: "Shown."))
        var copied: [String] = []
        let model = HomeLogModel(store: store, copy: { copied.append($0) }, observing: false)
        await model.loadText()
        let drawn = try #require(model.takes.first)
        #expect(try store.saveRerun(id: id, original: "Words.", text: "Newer."))
        #expect(!model.copyRerun(drawn))
        #expect(copied.isEmpty, "copied \(copied) instead of what was shown")
        let redrawn = try #require(model.takes.first)
        #expect(redrawn.rerunText == "Newer.")
        #expect(model.copyRerun(redrawn))
        #expect(copied == ["Newer."])
    }

    @Test func changesDuringASavedScanQueueOneMoreAndNeverRunTwo() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try dictate(store, minutes: 1, text: "kept")
        let audio = recording(id, minutes: 1)
        let first = DownloadGate(), second = DownloadGate()
        var calls = 0, running = 0, most = 0
        let changes = TestCell(0)
        let model = HomeLogModel(
            store: store,
            saved: {
                calls += 1
                let call = calls
                running += 1
                most = max(most, running)
                defer { running -= 1 }
                await (call == 1 ? first : second).wait()
                return call == 1 ? [audio] : []
            }, observing: false)
        model.observeSaved = { [base] onChange, onError in
            store.observeSavedRecordings(
                before: base, onError: { error in MainActor.assumeIsolated { onError(error) } },
                onChange: {
                    MainActor.assumeIsolated {
                        onChange()
                        changes.value += 1
                    }
                })
        }
        model.purgeCenter = NotificationCenter()
        model.activate()
        await waitUntil { calls == 1 && model.savedObservationSettled }
        for minutes in [2.0, 3.0] {
            let seen = changes.value
            let failed = try store.begin(DictationStart(startedAt: base.addingTimeInterval(minutes * 60)))
            try store.finish(failed, status: .failed)
            await waitUntil { changes.value > seen }
        }
        for _ in 0..<50 { await Task.yield() }
        #expect(calls == 1, "a second scan started beside the first")
        await first.release()
        await waitUntil { calls == 2 }
        #expect(model.takes.first?.recoverable == nil, "the stale scan's result was applied")
        await second.release()
        for _ in 0..<50 { await Task.yield() }
        #expect(calls == 2 && most == 1)
        model.deactivate()
    }

    @Test func aReloadDuringASavedScanWaitsItsTurn() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let gate = DownloadGate()
        var calls = 0
        let model = HomeLogModel(
            store: store,
            saved: {
                calls += 1
                await gate.wait()
                return []
            }, observing: false)
        model.purgeCenter = NotificationCenter()
        model.activate()
        await waitUntil { calls == 1 }
        model.startReload()
        let reload = model.reloadTask
        try await Task.sleep(for: .milliseconds(500))
        #expect(calls == 1, "the reload started a second scan beside the first")
        await gate.release()
        await reload?.value
        #expect(calls == 2)
        model.deactivate()
    }

    @Test func expiryTakesCopyBeforeCleanupOnlyFromTheTakeThatExpired() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        var ids: [String] = []
        for (minutes, words) in [(0.0, "old words"), (60.0, "new words")] {
            let id = try store.begin(DictationStart(startedAt: base.addingTimeInterval(minutes * 60)))
            try store.recordTranscription(
                id, TranscriptionRecord(transcription: Transcription(text: words, processingSeconds: 0.1, engineID: "test"), rawText: words))
            try store.finish(id, status: .failed)
            ids.append(id)
        }
        let audio = [recording(ids[0], minutes: 0), recording(ids[1], minutes: 60)]
        let gate = DownloadGate()
        let hold = TestCell(false)
        let checked = TestCell<[[String]]>([])
        let checkedOnMain = TestCell(false)
        // The next scan is held, so only the change itself can have altered the rows.
        let model = HomeLogModel(
            store: store,
            saved: {
                if hold.value { await gate.wait() }
                return try audio.map { found in
                    var found = found
                    found.rawText = try store.dictation(id: found.id)?.rawText
                    return found
                }
            }, observing: false)
        model.fetchSavedTextIDs = { store, ids in
            checked.value.append(ids)
            checkedOnMain.value = Thread.isMainThread
            return try store.dictationIDsWithRawText(among: ids)
        }
        watchSaved(model, store: store)
        model.purgeCenter = NotificationCenter()
        model.activate()
        await waitUntil { model.takes.compactMap(\.rawText).count == 2 && model.savedObservationSettled }
        hold.value = true
        try store.pruneText(olderThan: base.addingTimeInterval(1_000))
        await waitUntil { model.takes.compactMap(\.rawText).count < 2 }
        #expect(model.takes.map(\.rawText) == ["new words", nil])
        #expect(checked.value.map(Set.init) == [Set(ids)])
        #expect(!checkedOnMain.value)
        model.deactivate()
        await gate.release()
    }

    @Test func textThatExpiresDuringABatchDeleteIsGoneBeforeItEnds() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let expiring = try dictate(store, minutes: 0, text: "old words")
        let second = try dictate(store, minutes: 60, text: "selected second")
        let first = try dictate(store, minutes: 61, text: "selected first")
        let failed = try store.begin(DictationStart(startedAt: base.addingTimeInterval(60)))
        try store.recordTranscription(
            failed,
            TranscriptionRecord(transcription: Transcription(text: "um raw", processingSeconds: 0.1, engineID: "test"), rawText: "um raw"))
        try store.finish(failed, status: .failed)
        let audio = recording(failed, minutes: 1)
        let held = TestCell<[@Sendable () -> Void]>([])
        let probe = FetchProbe()
        defer { probe.release() }
        let model = HomeLogModel(
            store: store,
            saved: {
                var found = audio
                found.rawText = try store.dictation(id: failed)?.rawText
                return [found]
            }, observing: false)
        watchSaved(model, store: store)
        model.purgeCenter = NotificationCenter()
        model.observeMatches = { store, limit, query, days, onError, onChange in
            store.observeHistory(
                limit: limit, query: query, days: days, includingAudioOnly: true, onError: onError,
                onChange: { matches in
                    held.value.append { onChange(matches) }
                    onChange(matches)
                })
        }
        model.deleteTake = { store, id, archive in
            if id == second { probe.hold() }
            try store.delete(id, archive: archive)
        }
        model.activate()
        await waitUntil { model.takes.count == 4 && model.savedObservationSettled }
        let stale = try #require(held.value.first)
        let batch = Task { await model.deleteSelected([first, second]) }
        await pollUntil { probe.started }
        // The read from before the first delete, delivered after it.
        stale()
        #expect(!model.takes.contains { $0.id == first }, "a deleted take came back")
        try store.pruneText(olderThan: base.addingTimeInterval(1_000))
        await pollUntil(deadline: .seconds(5)) {
            !model.takes.contains { $0.id == expiring } && model.takes.first { $0.id == failed }?.rawText == nil
        }
        #expect(!probe.finished, "the delete was no longer held")
        probe.release()
        #expect(await batch.value == [first, second])
        model.deactivate()
    }

    @Test(arguments: [false, true])
    func aBatchDeletePutsTheScanOffAndRunsItOnceAfter(closing: Bool) async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try dictate(store, minutes: 1, text: "one")
        let scan = DownloadGate()
        let probe = FetchProbe()
        defer { probe.release() }
        var calls = 0
        let model = HomeLogModel(
            store: store,
            saved: {
                calls += 1
                if calls == 1 { await scan.wait() }
                return []
            }, observing: false)
        model.purgeCenter = NotificationCenter()
        model.deleteTake = { store, id, archive in
            probe.hold()
            try store.delete(id, archive: archive)
        }
        model.activate()
        await waitUntil { calls == 1 && model.takes.count == 1 }
        // Queues a follow-up behind the held scan.
        model.purgeCenter.post(name: .savedRecordingsMayHaveChanged, object: nil)
        let batch = Task { await model.deleteSelected([id]) }
        await pollUntil { probe.started }
        if closing { model.deactivate() }
        await scan.release()
        try await Task.sleep(for: .milliseconds(200))
        #expect(calls == 1, "a queued scan started during the batch")
        probe.release()
        #expect(await batch.value == [id])
        await pollUntil(deadline: .seconds(5)) { calls == 2 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(calls == 2)
        model.deactivate()
    }

    @Test func deletingSeveralRestartsTheListAndTheScanOnce() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ids = try (1...3).map { try dictate(store, minutes: Double($0), text: "take \($0)") }
        let observed = TestCell(0), scans = TestCell(0)
        let model = HomeLogModel(
            store: store,
            saved: {
                scans.value += 1
                return []
            }, observing: false)
        model.observeMatches = { store, limit, query, days, onError, onChange in
            observed.value += 1
            return store.observeHistory(
                limit: limit, query: query, days: days, includingAudioOnly: true, onError: onError, onChange: onChange)
        }
        model.purgeCenter = NotificationCenter()
        model.activate()
        await waitUntil { model.takes.count == 3 && scans.value == 1 }
        let removed = await model.deleteSelected([ids[0], ids[1]])
        #expect(removed.count == 2)
        await waitUntil { scans.value == 2 }
        for _ in 0..<50 { await Task.yield() }
        #expect(observed.value == 2 && scans.value == 2, "\(observed.value) lists, \(scans.value) scans")
        #expect(model.takes.map(\.id) == [ids[2]])
        model.deactivate()
    }

    @Test(arguments: [false, true])
    func aLiveReadHeldPastADeleteCannotBringTheTakeBack(clearing: Bool) async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try dictate(store, minutes: 1, text: "gone soon")
        let held = TestCell<[@Sendable () -> Void]>([])
        let model = HomeLogModel(store: store, observing: false)
        model.observeMatches = { store, limit, query, days, onError, onChange in
            store.observeHistory(
                limit: limit, query: query, days: days, includingAudioOnly: true, onError: onError,
                onChange: { matches in
                    held.value.append { onChange(matches) }
                    onChange(matches)
                })
        }
        model.activate()
        await waitUntil { model.takes.map(\.id) == [id] }
        let stale = try #require(held.value.first)
        if clearing { #expect(await model.clearHistory()) } else { #expect(await model.delete(id)) }
        // The read from before, delivered after.
        stale()
        #expect(model.takes.isEmpty)
        model.deactivate()
    }

    @Test func noMatchTextWaitsForTheSearchToFinish() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try dictate(store, minutes: 1, text: "planning agenda")
        let model = HomeLogModel(store: store, observing: false)
        model.query = "agenda"
        #expect(model.emptyMessage == "Searching…")
        await model.reload()
        #expect(model.takes.count == 1)
        model.query = "zebra"
        #expect(model.emptyMessage == "Searching…")
        await model.reload()
        #expect(model.emptyMessage == "No takes match “zebra”.")
    }

    @Test func noTakesShowsOnlyAfterAnEmptyFirstAnswer() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = HomeLogModel(store: store, observing: false)
        #expect(model.emptyMessage == "" && model.showsFirstTimeOutline)
        await model.reload()
        #expect(model.emptyMessage == "No takes yet. Use your shortcut and talk, and they land here.")
        #expect(model.showsFirstTimeOutline)
    }

    @Test func clearingASearchKeepsWhatIsOnScreenUntilTheAnswer() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try dictate(store, minutes: 1, text: "planning agenda")
        let model = HomeLogModel(store: store, observing: false)
        await model.reload()

        model.query = "agenda"
        await model.reload()
        model.query = ""
        #expect(model.takes.map(\.text) == ["planning agenda"])
        await model.reload()
        #expect(model.takes.map(\.text) == ["planning agenda"])

        model.query = "zebra"
        await model.reload()
        model.query = ""
        #expect(model.emptyMessage == "No takes match “zebra”.")
        #expect(!model.showsFirstTimeOutline)
        await model.reload()
        #expect(model.takes.map(\.text) == ["planning agenda"])

        // Cleared before the search answered.
        model.query = "quartz"
        model.query = ""
        #expect(model.emptyMessage == "Searching…" && !model.showsFirstTimeOutline)
    }

    @Test func anAnswerForAnOldQueryArrivingLateIsDropped() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try dictate(store, minutes: 1, text: "planning agenda")
        let model = HomeLogModel(store: store, observing: false)
        let stale = FetchProbe()
        defer { stale.release() }
        model.fetchRecent = { store, limit in
            let rows = try store.recentTakes(limit: limit)
            stale.hold()
            return rows
        }
        let old = Task { await model.loadText() }
        await pollUntil { stale.started }
        try #require(stale.started, "the read never started")
        model.query = "zebra"
        stale.release()
        await old.value
        #expect(model.takes.isEmpty && model.emptyMessage == "Searching…")
        await model.loadText()
        #expect(model.emptyMessage == "No takes match “zebra”.")
    }

    @Test func deleteIsRefusedWhileThatTakeIsBeingRecovered() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let busy = try dictate(store, minutes: 1, text: "recovering")
        let model = HomeLogModel(store: store, observing: false)
        model.isRecovering = { $0 == busy }
        await model.reload()
        let removed = await model.delete(busy)
        #expect(!removed)
        #expect(model.deleteError != nil)
        #expect(model.takes.map(\.id) == [busy])
        #expect(try store.recentTakes(limit: 10).count == 1)
    }

    @Test func deleteNeedsASecondClickWithinTheWindow() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try dictate(store, minutes: 1, text: "twice")
        let model = HomeLogModel(store: store, observing: false)
        let release = TestCell(false)
        model.delay = { _ in while !release.value, !Task.isCancelled { await Task.yield() } }
        await model.reload()
        let take = try #require(model.takes.first)
        model.requestDelete(take)
        #expect(model.confirmingDeleteID == id)
        release.value = true
        await waitUntil { model.confirmingDeleteID == nil }
        #expect(try store.recentTakes(limit: 10).count == 1)
        release.value = false
        model.requestDelete(take)
        model.requestDelete(take)
        await waitUntil { model.takes.isEmpty }
        #expect(model.takes.isEmpty)
        #expect(try store.recentTakes(limit: 10).isEmpty)
    }

    @Test func olderTakesLoadInPagesAndANewTakeKeepsTheGrownLimit() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        for index in 0..<120 { try dictate(store, minutes: Double(index), text: "take \(index)") }
        let model = HomeLogModel(store: store)
        await waitUntil { !model.takes.isEmpty }
        #expect(model.takes.count == 50 && model.hasMore)
        model.loadOlder()
        await waitUntil { model.takes.count == 100 }
        #expect(model.takes.count == 100 && model.hasMore)
        model.loadOlder()
        await waitUntil { model.takes.count == 120 }
        #expect(model.takes.count == 120 && !model.hasMore)
        try dictate(store, minutes: 500, text: "brand new")
        await waitUntil { model.takes.first?.text == "brand new" }
        #expect(model.takes.count == 121 && !model.hasMore)
        model.deactivate()
        #expect(model.visibleLimit == 50)
    }

    @Test func exactlyOnePageHasNoOlderTakes() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        for index in 0..<50 { try dictate(store, minutes: Double(index), text: "take \(index)") }
        let model = HomeLogModel(store: store, observing: false)
        await model.reload()
        #expect(model.takes.count == 50 && !model.hasMore)
    }

    @Test func copyBeforeCleanupUsesTheRawTextOnlyWhenItDiffers() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let changed = try store.begin(DictationStart(startedAt: base.addingTimeInterval(120), target: DictationTarget()))
        try store.recordTranscription(
            changed,
            TranscriptionRecord(transcription: Transcription(text: "um so basically ship it", processingSeconds: 0.1, engineID: "test"), rawText: "um so basically ship it"))
        try store.recordInsertion(changed, InsertionRecord(finalText: "Ship it."))
        let same = try store.begin(DictationStart(startedAt: base.addingTimeInterval(60), target: DictationTarget()))
        try store.recordTranscription(
            same, TranscriptionRecord(transcription: Transcription(text: "already clean", processingSeconds: 0.1, engineID: "test"), rawText: "already clean"))
        try store.recordInsertion(same, InsertionRecord(finalText: "already clean"))
        let bare = try dictate(store, minutes: 0, text: "no raw stored")
        var copied: [String] = []
        let model = HomeLogModel(store: store, copy: { copied.append($0) }, observing: false)
        await model.reload()
        let byID = Dictionary(uniqueKeysWithValues: model.takes.map { ($0.id, $0) })
        #expect(byID[changed]?.rawText == "um so basically ship it")
        #expect(byID[same]?.rawText == nil)
        #expect(byID[bare]?.rawText == nil)
        model.copyRaw(try #require(byID[changed]))
        #expect(copied == ["um so basically ship it"] && model.lastCopiedID == changed)
        model.copyRaw(try #require(byID[same]))
        #expect(copied.count == 1)
    }

    @Test func copiedStateClearsAfterTheDelayOnATestClock() async throws {
        let gate = TestCell(false)
        let waited = TestCell<[Duration]>([])
        let model = HomeLogModel(copy: { _ in })
        model.delay = { duration in
            waited.value.append(duration)
            while !gate.value { await Task.yield() }
        }
        let take = HomeTake(id: "a", startedAt: base, text: "hello", appName: nil)
        model.copy(take)
        #expect(model.lastCopiedID == "a")
        await waitUntil { !waited.value.isEmpty }
        #expect(waited.value == [.seconds(2)])
        #expect(model.lastCopiedID == "a")
        gate.value = true
        await waitUntil { model.lastCopiedID == nil }
        #expect(model.lastCopiedID == nil)
    }

    @Test func aNewCopyIsNotClearedByTheOlderTimer() async throws {
        let started = TestCell(0)
        let open = TestCell<[Int]>([])
        let model = HomeLogModel(copy: { _ in })
        model.delay = { _ in
            started.value += 1
            let number = started.value
            while !open.value.contains(number), !Task.isCancelled { await Task.yield() }
        }
        let take = HomeTake(id: "a", startedAt: base, text: "one", appName: nil)
        model.copy(take)
        await waitUntil { started.value == 1 }
        model.copy(take)
        await waitUntil { started.value == 2 }
        open.value = [1]
        for _ in 0..<20 { await Task.yield() }
        #expect(model.lastCopiedID == "a")
        open.value = [1, 2]
        await waitUntil { model.lastCopiedID == nil }
        #expect(model.lastCopiedID == nil)
    }

    @Test func emptyMessageNamesTheQueryOnlyWhenSearching() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = HomeLogModel(store: store, observing: false)
        await model.reload()
        #expect(model.emptyMessage == "No takes yet. Use your shortcut and talk, and they land here.")
        model.query = "zebra"
        await model.reload()
        #expect(model.takes.isEmpty)
        #expect(model.emptyMessage == "No takes match “zebra”.")
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        await pollUntil(sourceLocation: sourceLocation, condition)
    }

    @Test func finishedTakesAppearWithoutReloading() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try dictate(store, minutes: 1, text: "first")
        let model = HomeLogModel(store: store)
        await waitUntil { model.takes.map(\.text) == ["first"] }
        #expect(model.takes.map(\.text) == ["first"])
        try dictate(store, minutes: 2, text: "second")
        await waitUntil { model.takes.count == 2 }
        #expect(model.takes.map(\.text) == ["second", "first"])
    }

    @Test func observedChangesRefetchSavedAudio() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try dictate(store, minutes: 1, text: "kept")
        let audio = recording(id, minutes: 1)
        let audioSaved = TestCell(false)
        let model = HomeLogModel(store: store, saved: { audioSaved.value ? [audio] : [] })
        await waitUntil { model.takes.count == 1 }
        #expect(model.takes.first?.recoverable == nil)
        audioSaved.value = true
        try dictate(store, minutes: 2, text: "newer")
        await waitUntil { model.takes.first(where: { $0.id == id })?.recoverable != nil }
        #expect(model.takes.first(where: { $0.id == id })?.recoverable == audio)
    }

    @Test func recoverEnabledFollowsObservableState() async {
        let gate = RecoverGate()
        let model = HomeLogModel(canRecover: { gate.open })
        #expect(model.recoverEnabled)
        gate.open = false
        await waitUntil { !model.recoverEnabled }
        #expect(!model.recoverEnabled)
        gate.open = true
        await waitUntil { model.recoverEnabled }
        #expect(model.recoverEnabled)
    }

    @Test func recoverEnabledRefreshesOnDemandForPlainState() {
        let allowed = TestCell(false)
        let model = HomeLogModel(canRecover: { allowed.value })
        #expect(!model.recoverEnabled)
        allowed.value = true
        model.refreshRecoverability()
        #expect(model.recoverEnabled)
    }

    @Test func swappingTheStoreRestartsTheObservation() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = HomeLogModel()
        model.store = store
        try dictate(store, minutes: 1, text: "late arrival")
        await waitUntil { model.takes.count == 1 }
        #expect(model.takes.map(\.text) == ["late arrival"])
    }

    @Test func guardedCopyMarksTheClipboardConcealed() {
        let board = NSPasteboard(name: NSPasteboard.Name("mouthtype-home-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        HomeLogModel.guardedCopy("hello", to: SystemPasteboard(board))
        let types = Set((board.types ?? []).map(\.rawValue))
        #expect(board.string(forType: .string) == "hello")
        #expect(types.isSuperset(of: PasteboardSession.concealedMarkers))
    }

    @Test func cardAndMenuCopiesMarkTheClipboardConcealed() {
        let board = NSPasteboard(name: NSPasteboard.Name("mouthtype-card-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        SystemClipboard(board).write("secret")
        let types = Set((board.types ?? []).map(\.rawValue))
        #expect(board.string(forType: .string) == "secret")
        #expect(types.isSuperset(of: PasteboardSession.concealedMarkers))
    }

    @Test func observationStopsOnDeactivateAndRestartsFreshOnActivate() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try dictate(store, minutes: 1, text: "first")
        let model = HomeLogModel(store: store, observing: false)
        #expect(model.takes.isEmpty && !model.isActive)
        model.activate()
        await waitUntil { model.takes.count == 1 }
        model.deactivate()
        try dictate(store, minutes: 2, text: "while closed")
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.takes.map(\.text) == ["first"])
        model.activate()
        await waitUntil { model.takes.count == 2 }
        #expect(model.takes.map(\.text) == ["while closed", "first"])
    }

    @Test func storeSwapWhileInactiveDoesNotObserve() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try dictate(store, minutes: 1, text: "first")
        let model = HomeLogModel(observing: false)
        model.store = store
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.takes.isEmpty)
    }

    @Test func aStaleAudioScanNeverOverwritesANewerOne() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try dictate(store, minutes: 1, text: "kept")
        let audio = recording(id, minutes: 1)
        var calls = 0
        let stale = FetchProbe()
        let hold = DownloadGate()
        let model = HomeLogModel(
            store: store,
            saved: {
                calls += 1
                if calls == 1 {
                    stale.markStarted()
                    await hold.wait()
                    stale.markFinished()
                    return []
                }
                return [audio]
            }, observing: false)
        await model.loadText()
        async let slow: Void = model.reload()
        await pollUntil { stale.started }
        try #require(stale.started, "the older scan never started")
        await model.reload()
        #expect(model.takes.first?.recoverable == audio)
        await hold.release()
        // Awaiting the older reload waits for its empty scan to come back and be applied or dropped.
        await slow
        #expect(stale.finished)
        #expect(model.takes.first?.recoverable == audio)
    }

    @Test func aReloadFinishingAfterDeactivateAppliesNothingAndStartsNoScan() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try dictate(store, minutes: 1, text: "first")
        var scans = 0
        let model = HomeLogModel(
            store: store,
            saved: {
                scans += 1; return []
            }, observing: false)
        // The reload's read comes back empty, so applying it would blank the rows the observation delivered.
        let stale = FetchProbe()
        defer { stale.release() }
        model.fetchRecent = { _, _ in
            stale.hold(); return []
        }
        model.activate()
        await waitUntil { model.takes.count == 1 }
        model.startReload()
        let reload = model.reloadTask
        // Deactivate only once the reload's read is really in flight.
        await pollUntil { stale.started }
        try #require(stale.started, "the reload's read never started")
        model.deactivate()
        let scansAfterDeactivate = scans
        stale.release()
        await pollUntil { stale.finished }
        try #require(stale.finished, "the reload's read never finished")
        // The reload has applied or dropped its empty result once its own task completes.
        await reload?.value
        #expect(model.takes.map(\.text) == ["first"])
        #expect(scans == scansAfterDeactivate)
    }

    @Test func aSlowOldReloadNeverOverwritesAReopenedPage() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try dictate(store, minutes: 1, text: "old")
        let model = HomeLogModel(store: store, observing: false)
        let stale = FetchProbe()
        defer { stale.release() }
        model.fetchRecent = { store, limit in
            let rows = try store.recentTakes(limit: limit)
            stale.hold()
            return rows
        }
        model.activate()
        model.startReload()
        let reload = model.reloadTask
        await pollUntil { stale.started }
        try #require(stale.started, "the reload's read never started")
        model.deactivate()
        try dictate(store, minutes: 2, text: "new")
        model.activate()
        await waitUntil { model.takes.map(\.text) == ["new", "old"] }
        stale.release()
        await pollUntil { stale.finished }
        try #require(stale.finished, "the reload's read never finished")
        // The reload has applied or dropped its stale rows once its own task completes.
        await reload?.value
        #expect(model.takes.map(\.text) == ["new", "old"])
    }

    private func watchSaved(_ model: HomeLogModel, store: TranscriptStore) {
        model.observeSaved = { [base] onChange, onError in
            store.observeSavedRecordings(
                before: base, onError: { error in MainActor.assumeIsolated { onError(error) } },
                onChange: { MainActor.assumeIsolated { onChange() } })
        }
    }

    @Test func anOrdinaryTakeScansForSavedRecordingsOnceAndAFailedOneScansAgain() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let scans = TestCell(0)
        let model = HomeLogModel(
            store: store,
            saved: {
                scans.value += 1; return []
            }, observing: false)
        watchSaved(model, store: store)
        // Its own center: a purge posted by another test running alongside would otherwise add a scan here.
        model.purgeCenter = NotificationCenter()
        model.activate()
        await waitUntil { scans.value == 1 && model.savedObservationSettled }
        #expect(scans.value == 1)

        // A take's commits (start, capture, transcription, insertion) add up to one scan, for the row that appeared.
        let id = try store.begin(DictationStart(startedAt: base.addingTimeInterval(60)))
        try store.recordCapture(id, CaptureRecord(audioMs: 1000))
        try store.recordInsertion(id, InsertionRecord(finalText: "spoken"))
        await waitUntil { scans.value == 2 && model.takes.count == 1 }
        #expect(scans.value == 2)

        // A take that fails has no text row, so only its own invalidation reaches the page.
        let failed = try store.begin(DictationStart(startedAt: base.addingTimeInterval(120)))
        try store.finish(failed, status: .failed, errorMessage: "boom")
        await waitUntil { scans.value == 3 }
        #expect(scans.value == 3)
        model.deactivate()
    }

    @Test func aFailedTakeAndAPurgeStillUpdateHome() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let failed = try store.begin(DictationStart(startedAt: base.addingTimeInterval(120)))
        let listed = TestCell<[RecoverableDictation]>([])
        let model = HomeLogModel(store: store, saved: { listed.value }, observing: false)
        watchSaved(model, store: store)
        let purges = NotificationCenter()
        model.purgeCenter = purges
        model.activate()
        await waitUntil { model.savedObservationSettled }
        listed.value = [recording(failed, minutes: 2)]
        try store.finish(failed, status: .failed, errorMessage: "boom")
        await waitUntil { model.takes.map(\.id) == [failed] }
        #expect(model.takes.map(\.id) == [failed])

        // A purge removes files without touching a row the page can see.
        listed.value = []
        purges.post(name: .savedRecordingsMayHaveChanged, object: nil)
        await waitUntil { model.takes.isEmpty }
        #expect(model.takes.isEmpty)

        // Deleting the row also drops it from the scan's rows.
        listed.value = [recording(failed, minutes: 2)]
        model.attach(listed.value)
        try store.delete(failed)
        listed.value = []
        await waitUntil { model.takes.isEmpty }
        #expect(model.takes.isEmpty)
        model.deactivate()
    }

    @Test func aSearchThatHitsADamagedIndexRepairsItAndShowsResults() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("mouthtype.sqlite")
        var segment = Data()
        do {
            let id = try store.begin(DictationStart(startedAt: base))
            try store.recordInsertion(id, InsertionRecord(finalText: "spoken words"))
            segment =
                try await store.pool.read { db in
                    try Data.fetchOne(db, sql: "SELECT block FROM take_search_data WHERE id > 10 ORDER BY id LIMIT 1") ?? Data()
                }
            try #require(!segment.isEmpty)
        }
        // The store above stays open, so damage a copy at a new path and open that one.
        let damagedURL = dir.appendingPathComponent("damaged.sqlite")
        _ = try await store.pool.writeWithoutTransaction { try $0.checkpoint(.truncate) }
        var bytes = try Data(contentsOf: url)
        let range = try #require(bytes.range(of: segment))
        bytes.replaceSubrange(range, with: Data(repeating: 0, count: segment.count))
        try bytes.write(to: damagedURL)
        let damaged = try TranscriptStore(url: damagedURL)
        let model = HomeLogModel(store: damaged, observing: false)
        model.query = "spoken"
        model.activate()
        await waitUntil { model.takes.map(\.text) == ["spoken words"] }
        #expect(model.takes.map(\.text) == ["spoken words"])
        #expect(model.error == nil)
        model.deactivate()
    }

    @Test func finishedTakesGetRecoverFromTheirOwnAudio() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try dictate(store, minutes: 1, text: "kept")
        let audio = recording(id, minutes: 1)
        let model = HomeLogModel(store: store, observing: false)
        model.completedAudio = { rows in rows.contains { $0.id == id } ? [audio] : [] }
        await model.reload()
        #expect(model.takes.first?.recoverable == audio)
    }

    @Test func aTakeWhoseTextWasPrunedStaysAsAnAudioOnlyRowWithPlayAndRecover() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let kept = try dictate(store, minutes: 1, text: "old words")
        let gone = try dictate(store, minutes: 2, text: "old words too")
        let recent = try dictate(store, minutes: 10, text: "still has text")
        for id in [kept, gone, recent] {
            try store.recordCapture(id, CaptureRecord(audioMs: 1000, audioPath: "/tmp/\(id).wav"))
            try store.recordInsertion(id, InsertionRecord(finalText: id == recent ? "still has text" : "old words"))
        }
        try store.pruneText(olderThan: base.addingTimeInterval(5 * 60))
        let audio = recording(kept, minutes: 1)
        let model = HomeLogModel(store: store, observing: false)
        model.completedAudio = { rows in rows.filter { $0.id == kept }.map { _ in audio } }

        await model.reload()
        // The pruned take whose file is still there is listed with its audio and no text. The one whose file is gone has nothing to show.
        #expect(model.takes.map(\.id) == [recent, kept])
        let audioOnly = try #require(model.takes.last)
        #expect(audioOnly.text == nil && audioOnly.rawText == nil && audioOnly.recoverable == audio)

        // Searching only finds rows that still have text.
        model.query = "words"
        await model.reload()
        #expect(model.takes.isEmpty)
        model.query = "still"
        await model.reload()
        #expect(model.takes.map(\.id) == [recent])
    }

    @Test func completedAudioFollowsEachRowsPathAndIgnoresTheStampedExpiry() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = AudioArchive(supportDirectory: dir)
        let tone = (0..<16_000).map { 0.3 * sin(Float($0) * 0.2) }
        let kept = try dictate(store, minutes: 1, text: "kept")
        let expired = try dictate(store, minutes: 2, text: "expired")
        let missing = try dictate(store, minutes: 3, text: "missing")
        _ = try dictate(store, minutes: 4, text: "no audio")
        for (id, expires) in [(kept, base.addingTimeInterval(9_000)), (expired, base.addingTimeInterval(-5))] {
            let entry = try archive.write(samples: tone, id: id)
            try store.recordCapture(id, CaptureRecord(audioMs: 1000, audioPath: entry.url.path, audioExpiresAt: expires))
        }
        try store.recordCapture(missing, CaptureRecord(audioMs: 1000, audioPath: dir.appendingPathComponent("gone.wav").path))
        let found = DictationRecovery.completed(rows: try store.recentTakes(limit: 10))
        // The stamped expiry is stale once the policy changes; maintenance deletes expired files, so a file still
        // on disk is recoverable.
        #expect(Set(found.map(\.id)) == [kept, expired] && found.allSatisfy(\.isCompleted))

        // A path that stopped existing (account rename, migration) falls back to the archive's own file for the take.
        let moved = try dictate(store, minutes: 5, text: "moved")
        _ = try archive.write(samples: tone, id: moved)
        try store.recordCapture(moved, CaptureRecord(audioMs: 1000, audioPath: "/Users/old-name/audio/\(moved).wav"))
        let relocated = DictationRecovery.completed(rows: try store.recentTakes(limit: 10), archive: archive)
        #expect(Set(relocated.map(\.id)) == [kept, expired, moved])
        #expect(relocated.first { $0.id == moved }?.audioURL == archive.url(for: moved))
    }
}
