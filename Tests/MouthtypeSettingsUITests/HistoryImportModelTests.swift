import Foundation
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
        settings.model.historyImport.timeZone = TimeZone(identifier: "UTC")!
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
