import Foundation
import GRDB
import MouthtypeCore
import Testing

@testable import MouthtypeMac

/// The settings model of the transfer tests, with its own history store and a file to import.
@MainActor struct HistoryImportFixture {
    let settings: SettingsTransferFixture
    let store: TranscriptStore
    /// 2026-10-10 12:00 UTC.
    nonisolated static let now = Date(timeIntervalSince1970: 1_791_633_600)

    var model: HistoryImportModel { settings.model.historyImport }

    init() throws {
        settings = try SettingsTransferFixture()
        store = try TranscriptStore(url: settings.directory.appendingPathComponent("history.sqlite"))
        settings.model.home.store = store
        settings.model.historyImport.now = { Self.now }
        settings.model.historyImport.timeZone = { TimeZone(identifier: "UTC")! }
    }

    func tearDown() { settings.tearDown() }

    func file(_ rows: [(text: String, time: String)], name: String = "history.csv") throws -> URL {
        let header =
            "Original Transcript,Enhanced Transcript,Enhancement Model,Prompt Name,Transcription Model,Mode,Enhancement Time,Transcription Time,Timestamp,Duration"
        let url = settings.directory.appendingPathComponent(name)
        try ([header] + rows.map { "\($0.text),,,,model,Default,0,0.4,\($0.time),3.2" }).joined(separator: "\n")
            .write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func preview(_ url: URL, source: HistoryImportSource = .voiceInk) async {
        model.preview(fileURL: url, source: source)
        await model.task?.value
    }

    func confirm() async {
        model.confirmImport()
        await model.task?.value
    }

    func rows() throws -> Int { try store.dictationIDs().count }

    func makeInsertsFail() throws {
        let queue = try DatabaseQueue(path: settings.directory.appendingPathComponent("history.sqlite").path)
        try queue.write {
            try $0.execute(sql: "CREATE TRIGGER stop BEFORE INSERT ON dictation BEGIN SELECT RAISE(ABORT, 'no room'); END")
        }
    }
}

@MainActor @Suite(.serialized) struct HistoryImportModelTests {
    private static let rows = [("first words", "2026-10-09T10:00:00Z"), ("old words", "2026-01-01T10:00:00Z")]

    @Test func nothingIsWrittenUntilImportAndPausedHistoryDoesNotBlockIt() async throws {
        let fixture = try HistoryImportFixture()
        defer { fixture.tearDown() }
        fixture.settings.model.setHistoryPaused(true)
        await fixture.preview(try fixture.file(Self.rows))
        #expect(fixture.model.showing && fixture.model.phase == .preview && fixture.model.canImport)
        #expect(fixture.model.plan?.takes.count == 2)
        #expect(fixture.model.fileName == "history.csv")
        #expect(try fixture.rows() == 0)

        await fixture.confirm()
        #expect(fixture.model.phase == .done(added: 2))
        #expect(fixture.model.importedCount == 2)
        #expect(try fixture.rows() == 2)
        #expect(fixture.settings.model.historyPaused)

        fixture.model.cancel()
        #expect(!fixture.model.showing && fixture.model.plan == nil)

        await fixture.preview(try fixture.file(Self.rows))
        #expect(fixture.model.plan?.alreadyImported == 2)
        #expect(!fixture.model.canImport)
    }

    @Test func theTextLimitLeavesOlderTakesOutAndAChangeShowsTheNewList() async throws {
        let fixture = try HistoryImportFixture()
        defer { fixture.tearDown() }
        fixture.settings.model.setTextRetention(.days30)
        await fixture.preview(try fixture.file(Self.rows))
        #expect(fixture.model.plan?.tooOld == 1 && fixture.model.plan?.takes.map(\.text) == ["first words"])

        fixture.settings.model.setTextRetention(.forever)
        await fixture.confirm()
        #expect(fixture.model.phase == .preview && fixture.model.notice != nil)
        #expect(fixture.model.plan?.tooOld == 0 && fixture.model.plan?.takes.count == 2)
        #expect(try fixture.rows() == 0)

        await fixture.confirm()
        #expect(fixture.model.phase == .done(added: 2))
    }

    @Test func aRefusedFileSaysWhyAndWritesNothing() async throws {
        let fixture = try HistoryImportFixture()
        defer { fixture.tearDown() }
        await fixture.preview(try fixture.file(Self.rows), source: .typeWhisper)
        #expect(fixture.model.phase == .failed && fixture.model.error == "This isn't a TypeWhisper history export.")
        #expect(!fixture.model.canImport)
        await fixture.preview(fixture.settings.directory.appendingPathComponent("gone.csv"))
        #expect(fixture.model.phase == .failed && fixture.model.error != nil)
        #expect(try fixture.rows() == 0)

        fixture.settings.model.home.store = nil
        await fixture.preview(try fixture.file(Self.rows))
        #expect(fixture.model.phase == .failed && fixture.model.error?.contains("History is unavailable") == true)
    }

    @Test func cancelWhileReadingClosesTheSheet() async throws {
        let fixture = try HistoryImportFixture()
        defer { fixture.tearDown() }
        fixture.model.preview(fileURL: try fixture.file(Self.rows), source: .voiceInk)
        let reading = fixture.model.task
        #expect(fixture.model.phase == .reading)
        fixture.model.cancel()
        await reading?.value
        #expect(!fixture.model.showing && fixture.model.plan == nil && fixture.model.error == nil)
        #expect(try fixture.rows() == 0)
    }

    @Test func cancelDuringTheImportLeavesHistoryAsItWas() async throws {
        let fixture = try HistoryImportFixture()
        defer { fixture.tearDown() }
        await fixture.preview(try fixture.file(Self.rows))
        fixture.model.confirmImport()
        let writing = fixture.model.task
        fixture.model.cancel()
        // The sheet waits for the write to stop before it says nothing was added by closing.
        #expect(fixture.model.showing && fixture.model.isCancelling && fixture.model.isImporting)
        await writing?.value
        #expect(!fixture.model.showing)
        #expect(try fixture.rows() == 0)
    }

    @Test func removeTakesAwayTheImportedRows() async throws {
        let fixture = try HistoryImportFixture()
        defer { fixture.tearDown() }
        try fixture.store.begin(DictationStart(id: "mine"))
        await fixture.preview(try fixture.file(Self.rows))
        await fixture.confirm()
        #expect(fixture.model.importedCount == 2)
        await fixture.model.removeImported()
        #expect(fixture.model.importedCount == 0 && fixture.model.removeError == nil)
        #expect(try fixture.store.dictationIDs() == ["mine"])
    }

    @Test func aDictationInFlightHoldsImportAndRemoveButNotThePreview() async throws {
        let fixture = try HistoryImportFixture()
        defer { fixture.tearDown() }
        var reason: String? = "Finish or cancel the current dictation first."
        fixture.model.blocker = { reason }
        var writes: [Bool] = []
        fixture.model.writingChanged = { writes.append($0) }

        await fixture.preview(try fixture.file(Self.rows))
        #expect(fixture.model.phase == .preview && fixture.model.plan?.takes.count == 2)
        #expect(fixture.model.writeBlockReason == reason)
        await fixture.confirm()
        #expect(fixture.model.phase == .preview && writes.isEmpty)
        #expect(try fixture.rows() == 0)

        reason = nil
        await fixture.confirm()
        #expect(fixture.model.phase == .done(added: 2) && writes == [true, false] && !fixture.model.isWriting)

        reason = "Wait for the recovery to finish."
        await fixture.model.removeImported()
        #expect(fixture.model.removeError == reason && writes == [true, false])
        #expect(try fixture.rows() == 2)
        reason = nil
        await fixture.model.removeImported()
        #expect(fixture.model.removeError == nil && writes == [true, false, true, false])
        #expect(try fixture.rows() == 0)
    }

    @Test func everyWayAWriteEndsReportsItOver() async throws {
        let fixture = try HistoryImportFixture()
        defer { fixture.tearDown() }
        var writes: [Bool] = []
        fixture.model.writingChanged = { writes.append($0) }

        // The list changed under the preview.
        await fixture.preview(try fixture.file(Self.rows))
        try fixture.store.importHistory(Array(try #require(fixture.model.plan?.takes.prefix(1))), source: .voiceInk)
        await fixture.confirm()
        #expect(fixture.model.phase == .preview && writes == [true, false] && !fixture.model.isWriting)

        fixture.model.confirmImport()
        #expect(fixture.model.isWriting)
        let writing = fixture.model.task
        fixture.model.cancel()
        await writing?.value
        #expect(writes == [true, false, true, false] && !fixture.model.isWriting)

        // A store that can't be written to.
        await fixture.preview(try fixture.file([("another", "2026-10-09T11:00:00Z")]))
        try fixture.makeInsertsFail()
        await fixture.confirm()
        #expect(fixture.model.error?.hasPrefix("Nothing was imported.") == true)
        #expect(writes == [true, false, true, false, true, false] && !fixture.model.isWriting)
    }

    @Test func nothingIsReadOrImportedWhileHistoryIsClearingOrImportedTakesAreRemoved() async throws {
        let fixture = try HistoryImportFixture()
        defer { fixture.tearDown() }
        let url = try fixture.file(Self.rows)
        await fixture.preview(url)
        var seen: [String?] = []
        fixture.settings.model.home.clearingChanged = { clearing in
            guard clearing else { return }
            fixture.model.confirmImport()
            seen.append(fixture.model.isWriting ? "wrote" : nil)
            fixture.model.preview(fileURL: url, source: .voiceInk)
            seen.append(fixture.model.error)
        }
        #expect(await fixture.settings.model.home.clearHistory())
        #expect(seen == [nil, "Wait for history to finish clearing."])
        #expect(try fixture.rows() == 0)

        await fixture.preview(url)
        await fixture.confirm()
        seen = []
        fixture.model.writingChanged = { writing in
            guard writing else { return }
            fixture.model.preview(fileURL: url, source: .voiceInk)
            seen.append(fixture.model.error)
        }
        await fixture.model.removeImported()
        #expect(seen == ["Wait for the imported takes to be removed."])
    }

    @Test func theZoneIsReadWhenTheImportIsConfirmed() async throws {
        let fixture = try HistoryImportFixture()
        defer { fixture.tearDown() }
        var zone = TimeZone(identifier: "UTC")!
        fixture.model.timeZone = { zone }
        await fixture.preview(try fixture.file([("late words", "2026-10-09T23:30:00Z")]))
        zone = TimeZone(identifier: "Asia/Tokyo")!
        await fixture.confirm()
        let id = try #require(try fixture.store.dictationIDs().first)
        let record = try #require(try fixture.store.dictation(id: id))
        #expect(record.localDay == "2026-10-10" && record.utcOffsetS == 32_400)
    }

    @Test func homeSaysWhereATakeCameFromAndSuggestionsLeaveItOut() async throws {
        let fixture = try HistoryImportFixture()
        defer { fixture.tearDown() }
        await fixture.preview(try fixture.file(Self.rows))
        await fixture.confirm()

        let takes = HomeLogModel.takes(from: try fixture.store.recentTakes(limit: 10, includingAudioOnly: true))
        #expect(takes.map(\.importedFrom) == ["voiceink", "voiceink"])
        #expect(takes.allSatisfy { $0.recoverable == nil })
        #expect(takes.first.map { HistoryImportSource.takeLabel($0.importedFrom ?? "") } == "Imported from VoiceInk")

        let suggestions = SpellingSuggestionsModel(vocabulary: fixture.settings.vocabulary, store: fixture.store)
        #expect(try suggestions.fetchRecent(fixture.store, 10).isEmpty)
    }
}
