import Foundation
import GRDB
import Testing

@testable import MouthtypeCore

/// The `translated_to` column: which writes set it and which leave it NULL.
@Suite struct TranslatedTakeStoreTests {
    private let base = Date(timeIntervalSince1970: 1_791_806_400)

    private func withStore(_ body: (TranscriptStore) throws -> Void) throws {
        let directory = try SavedData.newTemporaryDirectory("translated")
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(try TranscriptStore(url: directory.appendingPathComponent("mouthtype.sqlite")))
    }

    private func begin(_ store: TranscriptStore) throws -> String {
        try store.begin(DictationStart(startedAt: base, target: DictationTarget(appName: "Notes"), language: "en"))
    }

    private func translated(_ text: String = "Hola.", keepsText: Bool = true) -> InsertionRecord {
        InsertionRecord(finalText: text, keepsText: keepsText, translatedTo: "es")
    }

    private func column(_ store: TranscriptStore, _ id: String) throws -> String? {
        try #require(try store.dictation(id: id)).translatedTo
    }

    @Test func aTranslatedFinalTextIsMarkedInBothRecords() throws {
        try withStore { store in
            let id = try begin(store)
            try store.recordInsertion(id, translated())
            #expect(try column(store, id) == "es")
            #expect(try store.recentTakes(limit: 1).first?.translatedTo == "es")
        }
    }

    @Test func aPausedOrEmptyFinalTextIsNotMarked() throws {
        try withStore { store in
            for record in [translated(keepsText: false), translated("")] {
                let id = try begin(store)
                try store.recordInsertion(id, record)
                #expect(try column(store, id) == nil)
                // The language it was dictated in stays on the row, as before.
                #expect(try store.dictation(id: id)?.language == "en")
            }
        }
    }

    /// Recovery and any later run write an untranslated final text through the same call.
    @Test func replacingTheFinalTextWithAnUntranslatedOneClearsTheMark() throws {
        try withStore { store in
            let id = try begin(store)
            try store.recordInsertion(id, translated())
            try store.recordInsertion(id, InsertionRecord(finalText: "Hello."))
            #expect(try column(store, id) == nil)
        }
    }

    @Test func aRerunSitsBesideTheTranslationAndKeepsTheMark() throws {
        try withStore { store in
            let id = try begin(store)
            try store.recordInsertion(id, translated())
            #expect(try store.saveRerun(id: id, original: "Hola.", text: "Hello."))
            let row = try #require(try store.dictation(id: id))
            #expect(row.finalText == "Hola." && row.translatedTo == "es")
        }
    }

    private let spoken = "Die Donaudampfschifffahrtsgesellschaftskapitänswitwe wartet."
    private let english = "The widow of a Danube steamship company captain is waiting."

    private func counted(_ store: TranscriptStore, _ record: InsertionRecord) throws -> Int? {
        let id = try begin(store)
        try store.recordInsertion(id, record)
        return try #require(try store.dictation(id: id)).wordsFinal
    }

    @Test func aTranslatedTakeCountsTheSpokenWords() throws {
        try withStore { store in
            let record = InsertionRecord(finalText: english, detText: spoken, translatedTo: "en")
            try #expect(counted(store, record) == 3)
            // The characters stay those of the text delivered.
            try #expect(store.recentTakes(limit: 1).first?.finalText == english)
        }
    }

    @Test func recentPaceUsesTheSpokenWords() throws {
        try withStore { store in
            let id = try begin(store)
            try store.recordCapture(id, CaptureRecord(audioMs: 3000, voicedMs: 3000))
            try store.recordInsertion(id, InsertionRecord(finalText: english, detText: spoken, translatedTo: "en"))
            let summary = try store.stats(now: base, timeZone: .current)
            #expect(summary.recentWPM == 60)
            #expect(summary.wordsToday == 3)
        }
    }

    @Test func anUntranslatedTakeCountsTheFinalText() throws {
        try withStore { store in
            try #expect(counted(store, InsertionRecord(finalText: english, detText: spoken)) == 10)
        }
    }

    @Test func anEmptyTranslatedFinalTextCountsNothing() throws {
        try withStore { store in
            try #expect(counted(store, InsertionRecord(finalText: "", detText: spoken, translatedTo: "en")) == 0)
        }
    }

    @Test(arguments: [nil, "", "  "] as [String?])
    func aTranslatedTakeWithNoSpokenTextCountsTheFinalText(detText: String?) throws {
        try withStore { store in
            let record = InsertionRecord(finalText: english, detText: detText, translatedTo: "en")
            try #expect(counted(store, record) == 10)
        }
    }

    @Test func aPausedTranslatedTakeStillCountsTheSpokenWords() throws {
        try withStore { store in
            let record = InsertionRecord(finalText: english, detText: spoken, keepsText: false, translatedTo: "en")
            try #expect(counted(store, record) == 3)
        }
    }

    @Test func aPasswordTakeIsNeverMarked() throws {
        try withStore { store in
            let id = try begin(store)
            try store.finishSecureTake(id, translated(keepsText: false))
            #expect(try column(store, id) == nil)
            // One found out after its text was saved.
            let late = try begin(store)
            try store.recordInsertion(late, translated())
            try store.scrubSecureTake(late)
            #expect(try column(store, late) == nil)
        }
    }

    /// The text limit and Clear History drop the words and keep `language`, and the translation's language with it.
    @Test(arguments: [false, true])
    func droppingTheTextKeepsTheMarkAsItKeepsTheLanguage(cleared: Bool) throws {
        try withStore { store in
            let id = try begin(store)
            try store.recordInsertion(id, translated())
            if cleared {
                try store.clearHistory()
            } else {
                try store.pruneText(olderThan: base.addingTimeInterval(1))
            }
            let row = try #require(try store.dictation(id: id))
            #expect(row.finalText == nil && row.language == "en" && row.translatedTo == "es")
        }
    }

    @Test func aVersionNineDatabaseGainsTheColumnWithOldRowsUnmarked() throws {
        let directory = try SavedData.newTemporaryDirectory("translated-upgrade")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("mouthtype.sqlite")
        try SavedData.loadFixture("schema-v0.13.1.sql", into: url)
        do {
            let queue = try DatabaseQueue(path: url.path)
            try TranscriptStore.migrator.migrate(queue, upTo: "v9-imported-history")
            try #expect(queue.read { try $0.columns(in: "dictation").map(\.name).contains("translated_to") } == false)
        }
        let before = try SavedData.state(url)
        #expect(before.rows["dictation"] == 27)

        let store = try TranscriptStore(url: url)

        let after = try SavedData.state(url)
        #expect(after.rows == before.rows)
        #expect(after.digests == before.digests)
        try store.pool.read { db in
            try #expect(TranscriptStore.migrator.appliedMigrations(db).last == "v10-translated-takes")
            try #expect(Int.fetchOne(db, sql: "SELECT COUNT(*) FROM dictation WHERE translated_to IS NULL") == 27)
            try #expect(SavedData.indexedRowids(db) == SavedData.eligibleRowids(db))
        }
    }
}
