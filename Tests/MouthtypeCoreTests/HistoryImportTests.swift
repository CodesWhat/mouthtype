import CryptoKit
import Foundation
import Testing

@testable import MouthtypeCore

/// Files built from each app's documented export shape, with invented text.
enum HistoryImportSamples {
    static let voiceInkHeader =
        "Original Transcript,Enhanced Transcript,Enhancement Model,Prompt Name,Transcription Model,Mode,Enhancement Time,Transcription Time,Timestamp,Duration"

    static func voiceInkRow(_ original: String, _ enhanced: String = "", at time: String = "2025-06-01T10:00:00Z") -> String {
        "\(original),\(enhanced),,,parakeet,Default,0,0.4,\(time),3.2"
    }

    static func voiceInk(_ rows: [String]) -> Data { Data(([voiceInkHeader] + rows).joined(separator: "\n").utf8) }

    static func fluidVoice(_ entries: [Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "schemaVersion": ["major": 1, "minor": 0], "appVersion": "9.9", "exportedAt": "2025-06-02T00:00:00Z",
            "settings": ["customDictionaryEntries": []], "transcriptionHistory": entries,
        ])
    }

    static func fluidEntry(_ processed: String, raw: String = "um raw words", at time: String = "2025-06-01T10:00:00Z") -> [String: Any] {
        [
            "id": UUID().uuidString, "timestamp": time, "rawText": raw, "processedText": processed, "appName": "Notes",
            "windowTitle": "Secret plans", "characterCount": processed.count, "wasAIProcessed": true, "isStarred": false,
            "processingModel": "some-model",
            "audio": ["fileName": "a.wav", "durationMilliseconds": 900, "byteCount": 10, "sampleRate": 16000, "channels": 1],
        ]
    }

    static func typeWhisperRecord(_ text: String, at time: String = "2025-06-01T10:00:00Z") -> [String: Any] {
        [
            "timestamp": time, "text": text, "rawText": "um \(text)", "duration": 3.2, "words": 5, "engine": "engine",
            "language": "en", "model": "model", "app": ["name": "Mail", "bundleId": "com.apple.mail", "url": "https://example.org/x"],
        ]
    }

    static func typeWhisper(_ records: [Any]) throws -> Data { try JSONSerialization.data(withJSONObject: records) }
}

@Suite struct HistoryImportTests {
    private typealias Samples = HistoryImportSamples
    /// 2026-01-01 00:00 UTC.
    private let now = Date(timeIntervalSince1970: 1_767_225_600)
    private let june = Date(timeIntervalSince1970: 1_748_772_000)

    private func parse(_ data: Data, _ source: HistoryImportSource) throws -> HistoryImportFile {
        try HistoryImport.parse(data, source: source, now: now)
    }

    private func refusal(_ data: Data, _ source: HistoryImportSource) -> String? {
        do {
            _ = try parse(data, source)
            return nil
        } catch {
            return (error as? HistoryImportRefusal)?.message
        }
    }

    // MARK: VoiceInk

    /// VoiceInk doesn't wrap a field whose only line breaks are `\r\n`, and ends each row with a bare `\n`.
    @Test(arguments: [
        "Original Transcript,Enhanced Transcript,Timestamp", "Timestamp,Original Transcript,Enhanced Transcript",
        "Timestamp,Enhanced Transcript,Original Transcript",
    ])
    func voiceInkKeepsWindowsLineBreaksInUnwrappedText(_ header: String) throws {
        let columns = header.components(separatedBy: ",")
        for enhanced in [false, true] {
            for text in ["first line\r\nsecond line", "\r\nstarts and ends\r\n", "one\r\ntwo\r\nthree \"\"quoted\"\""] {
                let expected = text.replacingOccurrences(of: "\"\"", with: "\"")
                func row(_ text: String, _ time: String) -> String {
                    let values = [
                        "Original Transcript": enhanced ? "heard" : text, "Enhanced Transcript": enhanced ? text : "",
                        "Timestamp": time,
                    ]
                    return columns.map { values[$0] ?? "" }.joined(separator: ",")
                }
                let lines = [header, row(text, "2025-06-01T10:00:00Z"), row("next row", "2025-06-01T10:00:01Z")]
                let data = lines.joined(separator: "\n") + "\n"
                let file = try parse(Data(data.utf8), .voiceInk)
                #expect(file.takes.map { Array($0.text.utf8) } == [Array(expected.utf8), Array("next row".utf8)], "\(header) \(enhanced)")
                #expect(file.takes.first?.rawText == (enhanced ? "heard" : expected))
                #expect((file.unreadable, file.badTime, file.noText) == (0, 0, 0))
            }
        }
    }

    @Test func voiceInkSavedAgainWithWindowsRowEndingsSplitsRowsThere() throws {
        let data = Data(
            ("Timestamp,Enhanced Transcript,Original Transcript\r\n2025-06-01T10:00:00Z,,plain\r\n"
                + "2025-06-01T10:00:01Z,,\"two\r\nlines\"\r\n2025-06-01T10:00:02Z,,last\r\n").utf8)
        let file = try parse(data, .voiceInk)
        #expect(file.takes.map { Array($0.text.utf8) } == ["plain", "two\r\nlines", "last"].map { Array($0.utf8) })
        #expect(file.unreadable == 0)
    }

    @Test func voiceInkRowsWithTooManyColumnsCannotBeRead() throws {
        let commas = String(repeating: ",", count: 500_000)
        let file = try parse(
            Samples.voiceInk([Samples.voiceInkRow("before"), commas, Samples.voiceInkRow("after", at: "2025-06-01T10:00:01Z")]),
            .voiceInk)
        #expect(file.takes.map(\.text) == ["before", "after"])
        #expect(file.unreadable == 1)

        // A header may have other columns, up to the cap.
        let wide = Samples.voiceInkHeader + String(repeating: ",x", count: VoiceInkCSV.maximumColumns - 10)
        #expect(refusal(Data(wide.utf8), .voiceInk) == nil)
        #expect(refusal(Data((wide + ",x").utf8), .voiceInk)?.contains("VoiceInk") == true)
        #expect(refusal(Data(commas.utf8), .voiceInk)?.contains("VoiceInk") == true)
    }

    // MARK: Times

    /// All say 10:00 UTC on 1 June 2025.
    @Test(arguments: [
        "2025-06-01T10:00:00Z", "2025-06-01T10:00:00.000Z", "2025-06-01T12:00:00+02:00", "2025-06-01T12:00:00+0200",
        "2025-06-01T04:30:00-05:30", "2025-06-01T12:00:00.000000+02:00",
    ])
    func wholeISO8601TimesAreRead(_ time: String) throws {
        let file = try parse(Samples.voiceInk([Samples.voiceInkRow("x", at: time)]), .voiceInk)
        #expect(file.takes.map(\.startedAt) == [june])
        #expect(file.badTime == 0)
    }

    @Test(arguments: [
        "2025-06-01T10:00:00Zjunk", "2025-06-01T10:00:00Z ", " 2025-06-01T10:00:00Z", "2025-06-01T10:00:00+02:00x",
        "2025-02-30T10:00:00Z", "2025-02-29T10:00:00Z", "2025-06-31T10:00:00Z", "2025-13-01T10:00:00Z", "2025-00-10T10:00:00Z",
        "2025-06-00T10:00:00Z", "2025-06-01T24:00:00Z", "2025-06-01T10:60:00Z", "2025-06-01T10:00:60Z", "2025-06-01 10:00:00Z",
        "2025-06-01T10:00:00", "2025-06-01", "2025-6-1T10:00:00Z", "2025-06-01T10:00:00.Z", "2025-06-01T10:00:00+24:00",
        "2025-06-01T10:00Z",
    ])
    func anythingElseIsAnUnusableTime(_ time: String) throws {
        let file = try parse(try Samples.fluidVoice([Samples.fluidEntry("x", at: time)]), .fluidVoice)
        #expect(file.takes.isEmpty)
        #expect(file.badTime == 1)
    }

    @Test func leapDaysAreReadInLeapYears() throws {
        let file = try parse(Samples.voiceInk([Samples.voiceInkRow("x", at: "2024-02-29T10:00:00Z")]), .voiceInk)
        #expect(file.takes.count == 1)
    }

    @Test func voiceInkTakesTheEnhancedTextAndKeepsTheOriginal() throws {
        let file = try parse(
            Samples.voiceInk([
                Samples.voiceInkRow("um the first one", "The first one."),
                Samples.voiceInkRow("the second one", "", at: "2025-06-01T10:00:01Z"),
                Samples.voiceInkRow("the third one", "   ", at: "2025-06-01T10:00:02Z"),
            ]), .voiceInk)
        #expect(file.takes.map(\.text) == ["The first one.", "the second one", "the third one"])
        #expect(file.takes.map(\.rawText) == ["um the first one", "the second one", "the third one"])
        #expect(file.takes.first?.startedAt == june)
        #expect(file.takes.allSatisfy { $0.appName == nil && $0.appBundleID == nil })
        #expect((file.unreadable, file.badTime, file.noText, file.tooLong, file.repeated) == (0, 0, 0, 0, 0))
    }

    /// Each pair is a field as VoiceInk's writer puts it in the file, and the text it stands for.
    @Test(arguments: [
        TextCase(#"he said ""go"" twice"#, #"he said "go" twice"#),
        TextCase(#"""Go"" he said"#, #""Go" he said"#),
        TextCase(#"""quoted"""#, #""quoted""#),
        TextCase(#""""#, #"""#),
        TextCase(#""""""#, #""""#),
        TextCase(#"a 6"" pipe"#, #"a 6" pipe"#),
        TextCase("\"one, two\"", "one, two"),
        TextCase("\"\"\"Go,\"\" he said\"", "\"Go,\" he said"),
        TextCase("\"a \"\"b\"\", c\"", "a \"b\", c"),
        TextCase("\",\"\"\"", ",\""),
        TextCase("\"first\nsecond\"", "first\nsecond"),
        TextCase("\"first\r\nsecond \"\"x\"\"\"", "first\r\nsecond \"x\""),
    ])
    func voiceInkQuoting(_ field: TextCase) throws {
        let row = Samples.voiceInkRow(field.input)
        for ending in ["", "\n", "\r\n"] {
            let file = try parse(Data((Samples.voiceInkHeader + "\n" + row + ending).utf8), .voiceInk)
            #expect(file.takes.map(\.text) == [field.expected])
            #expect(file.unreadable == 0)
        }
    }

    @Test func voiceInkQuotingInTheFirstAndLastColumns() throws {
        let data = Data("Enhanced Transcript,Timestamp,Original Transcript\n\"\"hi\"\",2025-06-01T10:00:00Z,\"\"yo\"\"".utf8)
        let take = try #require(try parse(data, .voiceInk).takes.first)
        #expect(take.text == "\"hi\"")
        #expect(take.rawText == "\"yo\"")
    }

    @Test func voiceInkColumnsAreFoundByName() throws {
        let data = Data("Timestamp,Extra,Enhanced Transcript,Original Transcript\r\n2025-06-01T10:00:00Z,x,Done.,done\r\n\r\n".utf8)
        let take = try #require(try parse(data, .voiceInk).takes.first)
        #expect(take.text == "Done.")
        #expect(take.rawText == "done")
    }

    @Test(arguments: ["Original Transcript", "Enhanced Transcript", "Timestamp"])
    func voiceInkWithoutANeededColumnIsRefused(_ column: String) {
        let header = Samples.voiceInkHeader.replacingOccurrences(of: column, with: "Something")
        #expect(refusal(Data((header + "\n" + Samples.voiceInkRow("hello")).utf8), .voiceInk)?.contains("VoiceInk") == true)
    }

    @Test func voiceInkRowsThatCannotBeReadDoNotBlockTheRest() throws {
        let file = try parse(
            Samples.voiceInk([
                "too,short",
                "\"junk\" after,,,,,,,,2025-06-01T10:00:00Z,1",
                "\"never closed, ever,,,,,,,2025-06-01T10:00:00Z,1",
                Samples.voiceInkRow("kept"),
                Samples.voiceInkRow("too many") + ",extra",
            ]), .voiceInk)
        #expect(file.takes.map(\.text) == ["kept"])
        #expect(file.unreadable == 4)
    }

    // MARK: FluidVoice

    @Test func fluidVoiceReadsItsHistoryAndNothingElse() throws {
        let file = try parse(
            try Samples.fluidVoice([
                Samples.fluidEntry("Processed."),
                Samples.fluidEntry("  ", raw: "only raw", at: "2025-06-01T10:00:00.250Z"),
            ]), .fluidVoice)
        #expect(file.takes.map(\.text) == ["Processed.", "only raw"])
        #expect(file.takes.map(\.rawText) == ["um raw words", "only raw"])
        #expect(file.takes.map(\.appName) == ["Notes", "Notes"])
        #expect(file.takes.map(\.startedAt) == [june, june.addingTimeInterval(0.25)])
    }

    @Test func fluidVoiceEntriesThatCannotBeReadAreCounted() throws {
        var numberText = Samples.fluidEntry("x")
        numberText["processedText"] = 4
        numberText["rawText"] = 5
        var noTime = Samples.fluidEntry("no time")
        noTime["timestamp"] = 790_000_000
        var noApp = Samples.fluidEntry("no app", at: "2025-06-01T10:00:05Z")
        noApp["appName"] = NSNull()
        let file = try parse(try Samples.fluidVoice(["a string", NSNull(), 7, numberText, noTime, noApp]), .fluidVoice)
        #expect(file.takes.map(\.text) == ["no app"])
        #expect(file.takes.first?.appName == nil)
        #expect((file.unreadable, file.noText, file.badTime) == (3, 1, 1))
    }

    // MARK: TypeWhisper

    @Test func typeWhisperReadsOneObjectAndAnArray() throws {
        let one = try parse(try JSONSerialization.data(withJSONObject: Samples.typeWhisperRecord("alone")), .typeWhisper)
        #expect(one.takes.map(\.text) == ["alone"])
        let take = try #require(one.takes.first)
        #expect(take.rawText == "um alone")
        #expect(take.appName == "Mail")
        #expect(take.appBundleID == "com.apple.mail")

        let several = try parse(
            try Samples.typeWhisper([Samples.typeWhisperRecord("one"), Samples.typeWhisperRecord("two")]), .typeWhisper)
        #expect(several.takes.map(\.text) == ["one", "two"])
        #expect(try parse(Data("[]".utf8), .typeWhisper).takes.isEmpty)
    }

    @Test func otherTypeWhisperExportsAreRefused() throws {
        let dictionary = Data(#"[{"type":"term","original":"Kubernetes","caseSensitive":false,"isEnabled":true}]"#.utf8)
        let backup = Data(#"{"schemaVersion":1,"history":[],"snippets":[]}"#.utf8)
        for data in [dictionary, backup, Data("{}".utf8), Data("3".utf8), Data("[1,2]".utf8)] {
            #expect(refusal(data, .typeWhisper) != nil)
        }
    }

    // MARK: Every source

    @Test func theWrongFileForTheSourceIsRefused() throws {
        let files: [HistoryImportSource: Data] = [
            .voiceInk: Samples.voiceInk([Samples.voiceInkRow("hello")]),
            .fluidVoice: try Samples.fluidVoice([Samples.fluidEntry("hello")]),
            .typeWhisper: try Samples.typeWhisper([Samples.typeWhisperRecord("hello")]),
        ]
        for (actual, data) in files {
            for chosen in HistoryImportSource.allCases {
                let message = refusal(data, chosen)
                #expect((message == nil) == (actual == chosen), "\(actual) read as \(chosen): \(message ?? "accepted")")
                if let message { #expect(message.contains(chosen.appName)) }
            }
        }
    }

    @Test(arguments: HistoryImportSource.allCases)
    func aByteOrderMarkIsFineAndOtherEncodingsAreRefused(_ source: HistoryImportSource) throws {
        let data: Data =
            switch source {
            case .voiceInk: Samples.voiceInk([Samples.voiceInkRow("café")])
            case .fluidVoice: try Samples.fluidVoice([Samples.fluidEntry("café")])
            case .typeWhisper: try Samples.typeWhisper([Samples.typeWhisperRecord("café")])
            }
        #expect(try parse(Data([0xEF, 0xBB, 0xBF]) + data, source).takes.map(\.text) == ["café"])
        let text = try #require(String(data: data, encoding: .utf8))
        for encoding in [String.Encoding.utf16, .utf16LittleEndian, .utf16BigEndian, .isoLatin1] {
            let other = try #require(text.data(using: encoding))
            #expect(refusal(other, source)?.contains("UTF-8") == true, "encoding \(encoding.rawValue)")
        }
    }

    @Test(arguments: HistoryImportSource.allCases)
    func leftOutRowsAreCountedByReason(_ source: HistoryImportSource) throws {
        let long = String(repeating: "a", count: HistoryImport.maximumCharacters)
        let rows: [(text: String, time: String)] = [
            ("kept", "2025-06-01T10:00:00Z"),
            (long, "2025-06-01T10:00:01Z"),
            (long + "a", "2025-06-01T10:00:02Z"),
            ("   ", "2025-06-01T10:00:03Z"),
            ("unreadable time", "last Tuesday"),
            ("no time", ""),
            ("future", "2026-01-01T00:00:01Z"),
            ("right now", "2026-01-01T00:00:00Z"),
            ("too early", "1999-12-31T23:59:59Z"),
            ("first moment", "2000-01-01T00:00:00Z"),
            ("kept", "2025-06-01T10:00:00Z"),
        ]
        let data: Data =
            switch source {
            case .voiceInk: Samples.voiceInk(rows.map { Samples.voiceInkRow($0.text, at: $0.time) })
            case .fluidVoice: try Samples.fluidVoice(rows.map { Samples.fluidEntry($0.text, raw: "", at: $0.time) })
            case .typeWhisper:
                try Samples.typeWhisper(
                    rows.map { row in
                        var record = Samples.typeWhisperRecord(row.text, at: row.time)
                        record["rawText"] = ""
                        return record
                    })
            }
        let file = try parse(data, source)
        #expect(file.takes.map { $0.text.prefix(20) } == ["kept", long.prefix(20), "right now", "first moment"])
        #expect((file.tooLong, file.noText, file.badTime, file.repeated, file.unreadable) == (1, 1, 4, 1, 0))
    }

    @Test func theIDIsStableAndCoversSourceTimeAndText() {
        let take = ImportedTake(source: .voiceInk, startedAt: june, text: "hello")
        #expect(take.id == ImportedTake(source: .voiceInk, startedAt: june, text: "hello", rawText: "other", appName: "App").id)
        #expect(take.id != ImportedTake(source: .fluidVoice, startedAt: june, text: "hello").id)
        #expect(take.id != ImportedTake(source: .voiceInk, startedAt: june.addingTimeInterval(0.001), text: "hello").id)
        #expect(take.id != ImportedTake(source: .voiceInk, startedAt: june, text: "hello!").id)
        // Written out so a change to the hash, which would import everything a second time, shows up.
        let expected = SHA256.hash(data: Data("voiceink\u{1F}1748772000000\u{1F}hello".utf8))
        #expect(take.id == "import-" + DigestHex.string(expected))
    }

    @Test(arguments: HistoryImportSource.allCases)
    func moreThanTheTakeLimitIsRefused(_ source: HistoryImportSource) throws {
        let count = HistoryImport.maximumTakes + 1
        let data: Data =
            switch source {
            case .voiceInk: Samples.voiceInk(Array(repeating: Samples.voiceInkRow("x"), count: count))
            case .fluidVoice: Data((#"{"transcriptionHistory":["# + String(repeating: "1,", count: count - 1) + "1]}").utf8)
            case .typeWhisper: Data(("[" + String(repeating: "1,", count: count - 1) + "1]").utf8)
            }
        #expect(refusal(data, source)?.contains("100,000 takes") == true)
    }

    @Test(arguments: [HistoryImportSource.fluidVoice, .typeWhisper])
    func aFileOfMillionsOfTinyValuesIsRefusedBeforeItIsParsed(_ source: HistoryImportSource) {
        let message = "This file holds too many separate items to be a history export, so it can't be imported."
        // Each unit with what it and its comma weigh.
        for (unit, weight) in [("0", 1), ("{}", 2), ("[]", 2), (#""""#, 1)] {
            let list = String(repeating: unit + ",", count: HistoryImport.maximumWeight / weight) + unit
            let data = Data((#"{"transcriptionHistory":[],"other":["# + list + "]}").utf8)
            #expect(refusal(data, source) == message, "\(unit)")
        }
        let members = String(repeating: #""a":0,"#, count: HistoryImport.maximumWeight / HistoryImport.memberWeight)
        #expect(refusal(Data((#"{"transcriptionHistory":[],"# + members + #""a":0}"#).utf8), source) == message)
    }

    @Test func aSmallHistoryBesideMillionsOfNumbersImports() throws {
        let numbers = "[" + String(repeating: "0.25,", count: 8_000_000) + "0.25]"
        let data = Data(
            (#"{"voiceTraining":[{"word":"invented","samples":"# + numbers
                + #"}],"transcriptionHistory":[{"timestamp":"2025-06-01T10:00:00Z","rawText":"invented words"}]}"#).utf8)
        #expect(try parse(data, .fluidVoice).takes.map(\.text) == ["invented words"])
    }

    @Test func commasAndBracketsInsideTextDoNotCountTowardTheValueLimit() throws {
        let filler = String(repeating: #",[{\"\\"#, count: HistoryImport.maximumWeight / 2)
        let data = Data(
            (#"{"settings":""# + filler + #"","transcriptionHistory":[{"timestamp":"2025-06-01T10:00:00Z","rawText":"a, [b] {c}"}]}"#).utf8)
        #expect(try parse(data, .fluidVoice).takes.map(\.text) == ["a, [b] {c}"])
    }

    @Test func aFileOverTheSizeLimitIsRefusedWithoutBeingRead() throws {
        let directory = try SavedData.newTemporaryDirectory("import-size")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("big.csv")
        #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(HistoryImport.maximumBytes) + 1)
        try handle.close()
        #expect(throws: HistoryImportRefusal("This file is over 100 MB, so it can't be imported.")) {
            try HistoryImport.read(url, source: .voiceInk)
        }
    }

    @Test(arguments: HistoryImportSource.allCases)
    func readingCanBeCancelled(_ source: HistoryImportSource) throws {
        #expect(throws: CancellationError.self) {
            try HistoryImport.parse(Data("[]".utf8), source: source, isCancelled: { true })
        }
    }
}
