import Foundation
import Testing
import UniformTypeIdentifiers
import MouthtypeCore
@testable import MouthtypeMac

@Suite struct SpellingImportSourcesTests {
    private func library() throws -> (URL, FileVocabulary) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, FileVocabulary(url: dir.appendingPathComponent("dictionary.json")))
    }

    private func fixture(_ name: String) throws -> Data {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/SpellingImport/\(name)")
        return try Data(contentsOf: url)
    }

    private func preview(
        _ text: String, _ source: SpellingImportSource, fileName: String = "", saved: [DictionaryRule] = []
    ) throws -> SpellingImportPreview {
        let (dir, store) = try library()
        defer { try? FileManager.default.removeItem(at: dir) }
        for rule in saved { try store.save(heard: rule.heard, written: rule.written) }
        return try store.previewImport(Data(text.utf8), source: source, fileName: fileName)
    }

    private func rule(_ heard: String, _ written: String? = nil) -> DictionaryRule {
        DictionaryRule(heard: heard, written: written ?? heard)
    }

    private static let files: [(SpellingImportSource, String)] = [
        (.fluidVoice, "FluidVoice_Dictionary_2026-12-01.json"), (.typeWhisper, "dictionary-export.json"), (.aqua, "aqua-dictionary.txt"),
        (.aqua, "aqua-replacements.csv"), (.wordList, "word-list.txt"),
    ]

    @Test func fluidVoiceReadsWordsInBothShapesAndEveryReplacementSource() throws {
        let (dir, store) = try library()
        defer { try? FileManager.default.removeItem(at: dir) }
        let preview = try store.previewImport(try fixture("FluidVoice_Dictionary_2026-12-01.json"), source: .fluidVoice)
        #expect(preview.canImport && preview.skippedNote == "Left out: 1 case-sensitive.")
        #expect(preview.additions == [rule("Blorptastic"), rule("Quillowby"), rule("marrow fen", "Marrowfen")])
    }

    @Test func typeWhisperLeavesOutAndCountsEntriesThatAreOffOrRegularExpressions() throws {
        let (dir, store) = try library()
        defer { try? FileManager.default.removeItem(at: dir) }
        let preview = try store.previewImport(try fixture("dictionary-export.json"), source: .typeWhisper)
        #expect(preview.canImport)
        #expect(preview.additions == [rule("Blorptastic"), rule("zib zab", "ZibZab")])
        #expect(preview.rows.count == 2)
        #expect(preview.skippedOff == 2 && preview.skippedRegularExpressions == 1)
        #expect(preview.skippedNote == "Left out: 2 turned off, 1 regular expression.")
    }

    @Test func typeWhisperFileWithOnlySkippedEntriesImportsNothing() throws {
        let result = try preview(#"[{"type":"term","original":"a+","isEnabled":true,"isRegex":true}]"#, .typeWhisper)
        #expect(!result.canImport && result.rows.isEmpty && result.problem == nil)
        #expect(result.skippedNote == "Left out: 1 regular expression.")
    }

    @Test func typeWhisperCorrectionWithoutAReplacementIsLeftOutAndTheRestImports() throws {
        let json = """
            [{"type":"correction","original":"zib","isEnabled":true},
             {"type":"correction","original":"zab","replacement":"  ","isEnabled":true},
             {"type":"correction","original":"zub","replacement":"","isEnabled":false},
             {"type":"term","original":"Blorptastic","isEnabled":true}]
            """
        let result = try preview(json, .typeWhisper)
        #expect(result.canImport && result.additions == [rule("Blorptastic")] && result.rows.count == 1)
        #expect(result.skippedOff == 1 && result.skippedNoText == 2)
        #expect(result.skippedNote == "Left out: 1 turned off, 2 with no text to write.")
    }

    @Test func aquaTextReadsWordsPairsAndComments() throws {
        let (dir, store) = try library()
        defer { try? FileManager.default.removeItem(at: dir) }
        let preview = try store.previewImport(try fixture("aqua-dictionary.txt"), source: .aqua, fileName: "aqua-dictionary.txt")
        #expect(preview.canImport)
        #expect(preview.additions == [rule("Blorptastic"), rule("zib zab", "ZibZab"), rule("C#")])
        #expect(preview.rows.map(\.id) == [2, 4, 5])
    }

    @Test func aquaTextLineWithTwoTabsIsAnError() throws {
        let result = try preview("a\tb\tc\n", .aqua, fileName: "a.txt")
        #expect(!result.canImport && result.rows.count == 1)
    }

    @Test func aquaCSVReadsOneOrTwoColumnsWithAnOptionalHeader() throws {
        let (dir, store) = try library()
        defer { try? FileManager.default.removeItem(at: dir) }
        let preview = try store.previewImport(try fixture("aqua-replacements.csv"), source: .aqua, fileName: "Replacements.CSV")
        #expect(preview.canImport)
        #expect(preview.additions == [rule("zib zab", "ZibZab"), rule("Blorptastic"), rule("Marrow, Fen", "Marrowfen")])
        let bare = try self.preview("word\nBlorptastic\n", .aqua, fileName: "a.csv")
        #expect(bare.additions == [rule("Blorptastic")])
        let headerless = try self.preview("zib zab,ZibZab\nBlorptastic,\n", .aqua, fileName: "a.csv")
        #expect(headerless.additions == [rule("zib zab", "ZibZab"), rule("Blorptastic")])
        #expect(!(try self.preview("a,b,c\n", .aqua, fileName: "a.csv")).canImport)
        #expect(!(try self.preview(",ZibZab\n", .aqua, fileName: "a.csv")).canImport)
    }

    @Test(arguments: [
        #"["Blorptastic","Quillowby"]"#, #"{"words":["Blorptastic","Quillowby"]}"#, #"{"version":2,"terms":["Blorptastic","Quillowby"]}"#,
    ])
    func aquaJSONReadsAListOfWords(json: String) throws {
        let result = try preview(json, .aqua, fileName: "dictionary.json")
        #expect(result.canImport && result.additions == [rule("Blorptastic"), rule("Quillowby")])
    }

    @Test(arguments: [#"[{"from":"zib zab","to":"ZibZab","id":1}]"#, #"{"replacements":[{"from":"zib zab","to":"ZibZab"}]}"#])
    func aquaJSONReadsAListOfReplacements(json: String) throws {
        let result = try preview(json, .aqua, fileName: "replacements.json")
        #expect(result.canImport && result.additions == [rule("zib zab", "ZibZab")])
    }

    @Test(arguments: [
        "{}", #"{"a":["x"],"b":["y"]}"#, #"{"data":{"words":["x"]}}"#, #""Blorptastic""#, "7", #"["x",{"from":"a","to":"b"}]"#,
        #"[{"from":"a"}]"#, #"[{"word":"a"}]"#, "[1,2]", "not json",
    ])
    func aquaJSONRefusesOtherShapes(json: String) throws {
        let result = try preview(json, .aqua, fileName: "a.json")
        #expect(!result.canImport && result.rows.isEmpty)
        #expect(result.problem == "This file isn't an Aqua Voice dictionary or replacements file.")
    }

    @Test func wordListTakesEveryLineAsOneName() throws {
        let (dir, store) = try library()
        defer { try? FileManager.default.removeItem(at: dir) }
        let preview = try store.previewImport(try fixture("word-list.txt"), source: .wordList)
        #expect(preview.canImport)
        #expect(preview.additions == [rule("Blorptastic"), rule("Quillow by the sea"), rule("#hashtag")])
        let tabbed = try self.preview("zib zab\tZibZab\n", .wordList)
        #expect(!tabbed.canImport && tabbed.rows.count == 1)
    }

    @Test(arguments: [
        (SpellingImportSource.fluidVoice, "voiceink-dictionary.json"), (.fluidVoice, "dictionary-export.json"),
        (.fluidVoice, "word-list.txt"), (.typeWhisper, "voiceink-dictionary.json"),
        (.typeWhisper, "FluidVoice_Dictionary_2026-12-01.json"), (.typeWhisper, "word-list.txt"),
        (.voiceInk, "FluidVoice_Dictionary_2026-12-01.json"), (.voiceInk, "dictionary-export.json"),
        (.wordList, "voiceink-dictionary.json"), (.wordList, "dictionary-export.json"),
    ])
    func aFileFromAnotherAppIsRefused(source: SpellingImportSource, name: String) throws {
        let (dir, store) = try library()
        defer { try? FileManager.default.removeItem(at: dir) }
        let preview = try store.previewImport(try fixture(name), source: source, fileName: name)
        #expect(preview.problem != nil && preview.rows.isEmpty && !preview.canImport)
    }

    @Test(arguments: ["a.json", "a.txt", "a.csv"])
    func aquaRefusesAnotherAppsDictionary(fileName: String) throws {
        let (dir, store) = try library()
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["voiceink-dictionary.json", "FluidVoice_Dictionary_2026-12-01.json", "dictionary-export.json"] {
            let preview = try store.previewImport(try fixture(name), source: .aqua, fileName: fileName)
            #expect(preview.problem != nil && preview.rows.isEmpty && !preview.canImport)
        }
    }

    @Test func byteOrderMarkAndAnyLineEndingReadTheSame() throws {
        for (source, name) in Self.files {
            let (dir, store) = try library()
            defer { try? FileManager.default.removeItem(at: dir) }
            let text = try #require(String(data: try fixture(name), encoding: .utf8))
            let expected = try store.previewImport(Data(text.utf8), source: source, fileName: name).additions
            #expect(!expected.isEmpty)
            for ending in ["\n", "\r\n", "\r"] {
                let variant = "\u{feff}" + text.replacingOccurrences(of: "\n", with: ending)
                let preview = try store.previewImport(Data(variant.utf8), source: source, fileName: name)
                #expect(preview.canImport && preview.additions == expected, "\(name) with \(ending.debugDescription)")
            }
        }
    }

    @Test(arguments: [String.Encoding.utf16, .utf16LittleEndian, .utf16BigEndian, .utf32, .isoLatin1])
    func otherEncodingsAreRefused(encoding: String.Encoding) throws {
        for (source, name) in Self.files {
            let (dir, store) = try library()
            defer { try? FileManager.default.removeItem(at: dir) }
            var text = try #require(String(data: try fixture(name), encoding: .utf8))
            // Latin-1 is byte for byte ASCII until a letter outside it shows up.
            if encoding == .isoLatin1 { text = text.replacingOccurrences(of: "a", with: "\u{e9}") }
            let data = try #require(text.data(using: encoding))
            let preview = try store.previewImport(data, source: source, fileName: name)
            #expect(preview.problem != nil && preview.rows.isEmpty && !preview.canImport, "\(name)")
        }
    }

    @Test func fileSizeAndRowCapsApplyToEverySource() throws {
        let words = (0...SpellingCSV.maximumRows).map { "w\($0)" }
        let quoted = words.map { "\"\($0)\"" }.joined(separator: ",")
        let typeWhisper = words.map { "{\"type\":\"term\",\"original\":\"\($0)\",\"isEnabled\":true}" }.joined(separator: ",")
        let tooMany: [(SpellingImportSource, String, String)] = [
            (.fluidVoice, "a.json", "{\"customWords\":[\(quoted)],\"replacements\":[]}"), (.typeWhisper, "a.json", "[\(typeWhisper)]"),
            (.aqua, "a.json", "[\(quoted)]"), (.aqua, "a.txt", words.joined(separator: "\n")), (.aqua, "a.csv", words.joined(separator: "\n")),
            (.wordList, "a.txt", words.joined(separator: "\n")),
        ]
        for (source, name, text) in tooMany {
            let result = try preview(text, source, fileName: name)
            #expect(result.problem == "Import up to 5,000 spellings at a time." && !result.canImport, "\(source) \(name)")
            let large = try preview(String(repeating: "a", count: SpellingCSV.maximumBytes + 1), source, fileName: name)
            #expect(large.problem?.hasSuffix("of 1 MiB or smaller.") == true && !large.canImport, "\(source) \(name)")
        }
        let atCap = try preview(words.dropLast().joined(separator: "\n"), .wordList)
        #expect(atCap.canImport && atCap.additions.count == SpellingCSV.maximumRows)
    }

    @Test func overlongEntriesBlockTheImport() throws {
        let result = try preview("ok\n" + String(repeating: "x", count: 129), .wordList)
        #expect(!result.canImport && result.rows.count == 2)
    }

    @Test func emptyFilesHaveNothingToImport() throws {
        for (source, name, text) in [
            (SpellingImportSource.wordList, "a.txt", "\n \n"), (.aqua, "a.txt", "# only a comment\n"), (.aqua, "a.json", "[]"),
            (.typeWhisper, "a.json", "[]"), (.fluidVoice, "a.json", #"{"customWords":[],"replacements":[]}"#),
        ] {
            let result = try preview(text, source, fileName: name)
            #expect(result.problem == "The file has no spellings to import." && !result.canImport)
        }
    }

    @Test func savedSpellingsAreSkippedAndKeptAsTheyAre() throws {
        for (source, name) in Self.files {
            let (dir, store) = try library()
            defer { try? FileManager.default.removeItem(at: dir) }
            try store.save(heard: "blorptastic", written: "Blorptastic")
            let preview = try store.previewImport(try fixture(name), source: source, fileName: name)
            #expect(preview.canImport, "\(name)")
            #expect(preview.rows.contains { $0.status == .existing }, "\(name)")
            try store.importSpellings(preview)
            #expect(try store.allRules().first == rule("blorptastic", "Blorptastic"))
            #expect(try store.allRules().count == 1 + preview.additions.count)
            let again = try store.previewImport(try fixture(name), source: source, fileName: name)
            #expect(again.additions.isEmpty && !again.canImport)
        }
    }

    @Test func repeatsAreDuplicatesAndDifferentSpellingsConflict() throws {
        let repeated = try preview("Blorptastic\nBlorptastic\n", .wordList)
        #expect(repeated.rows.map(\.status) == [.add, .duplicate])
        let inFile = try preview("zib\tOne\nzib\tTwo\n", .aqua, fileName: "a.txt")
        #expect(!inFile.canImport)
        #expect(inFile.rows.map(\.status) == [.add, .invalid("Conflicts with another row in this file.")])
        for (source, name) in Self.files {
            let (dir, store) = try library()
            defer { try? FileManager.default.removeItem(at: dir) }
            try store.save(heard: "blorptastic", written: "Something Else")
            let original = try Data(contentsOf: store.url)
            let preview = try store.previewImport(try fixture(name), source: source, fileName: name)
            #expect(!preview.canImport, "\(name)")
            #expect(throws: (any Error).self) { try store.importSpellings(preview) }
            #expect(try Data(contentsOf: store.url) == original)
        }
    }

    @Test(arguments: [
        (SpellingImportSource.fluidVoice, #"{"customWords":["Blorptastic"],"replacements":[{"from":["new paragraph"],"to":"\n\n"}]}"#),
        (
            .voiceInk,
            #"{"format":"voiceink.dictionary","vocabulary":[{"term":"Blorptastic"}],"replacements":[{"sources":["new paragraph"],"replacement":"\n\n"}]}"#
        ),
        (
            .typeWhisper,
            #"[{"type":"term","original":"Blorptastic","isEnabled":true},{"type":"correction","original":"new paragraph","replacement":"\n\n","isEnabled":true}]"#
        ),
    ])
    func aReplacementThatOnlyWritesLineBreaksIsLeftOut(source: SpellingImportSource, json: String) throws {
        let result = try preview(json, source)
        #expect(result.canImport && result.additions == [rule("Blorptastic")])
        #expect(result.skippedNote == "Left out: 1 with no text to write.")
    }

    @Test(arguments: ["words.csv", "words.tsv", "WORDS.CSV"])
    @MainActor func wordListRefusesCSVAndTSVThatThePickerLetsThrough(name: String) throws {
        let (dir, store) = try library()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(name)
        try Data("heard,written\nshawn,Sean\n".utf8).write(to: file)
        let type = try #require(UTType(filenameExtension: file.pathExtension.lowercased()))
        #expect(type.conforms(to: .plainText))
        let editor = SpellingEditor(store: store)
        editor.previewImport(fileURL: file, source: .wordList)
        #expect(editor.showingImport && !editor.canImport && editor.importPreview?.rows.isEmpty == true)
        #expect(editor.importPreview?.problem == "A word list is plain text with one word or phrase per line. For a table, save it as CSV and use Import CSV.")
    }

    @Test func caseSensitiveCorrectionsAreLeftOutAndTermsAreNot() throws {
        let typeWhisper = """
            [{"type":"correction","original":"US","replacement":"United States","caseSensitive":true,"isEnabled":true},
             {"type":"correction","original":"IT","replacement":"information technology","caseSensitive":true,"isEnabled":true},
             {"type":"term","original":"Blorptastic","caseSensitive":true,"isEnabled":true}]
            """
        let fluidVoice = """
            {"customWords":["Blorptastic"],"replacements":[{"from":["US"],"to":"United States","caseSensitive":true},
             {"from":["IT"],"to":"information technology","caseSensitive":true}]}
            """
        for (source, json) in [(SpellingImportSource.typeWhisper, typeWhisper), (.fluidVoice, fluidVoice)] {
            let result = try preview(json, source)
            #expect(result.canImport && result.additions == [rule("Blorptastic")])
            #expect(result.skippedNote == "Left out: 2 case-sensitive.")
        }
    }

    @Test func anEntryThatFitsSeveralReasonsCountsOnceInOrder() throws {
        let json = """
            [{"type":"correction","original":"a","replacement":"","caseSensitive":true,"isRegex":true,"isEnabled":false},
             {"type":"correction","original":"b","replacement":"","caseSensitive":true,"isRegex":true,"isEnabled":true},
             {"type":"correction","original":"c","replacement":"","caseSensitive":true,"isEnabled":true},
             {"type":"correction","original":"d","replacement":"D","caseSensitive":true,"isEnabled":true}]
            """
        let result = try preview(json, .typeWhisper)
        #expect(result.skippedNote == "Left out: 1 turned off, 1 regular expression, 1 with no text to write, 1 case-sensitive.")
        #expect(result.problem == nil && result.rows.isEmpty && !result.canImport)
        let fluidVoice = try preview(#"{"customWords":[],"replacements":[{"from":["a"],"to":" ","caseSensitive":true}]}"#, .fluidVoice)
        #expect(fluidVoice.skippedNote == "Left out: 1 with no text to write." && fluidVoice.problem == nil)
    }

    @Test func leftOutEntriesDoNotCountTowardTheRowCap() throws {
        func entries(_ count: Int, enabled: Bool) -> [String] {
            (0..<count).map { "{\"type\":\"term\",\"original\":\"\(enabled)\($0)\",\"isEnabled\":\(enabled)}" }
        }
        let json = "[" + (entries(SpellingCSV.maximumRows, enabled: true) + entries(3, enabled: false)).joined(separator: ",") + "]"
        let result = try preview(json, .typeWhisper)
        #expect(result.canImport && result.additions.count == SpellingCSV.maximumRows && result.skippedOff == 3)
    }

    @Test(arguments: ["word,\nBlorptastic,\n", "heard,written\nBlorptastic,Blorptastic\n"])
    func aquaCSVSkipsTheOtherHeaderRows(csv: String) throws {
        let result = try preview(csv, .aqua, fileName: "a.csv")
        #expect(result.canImport && result.additions == [rule("Blorptastic")] && result.rows.count == 1)
    }

    @Test func aquaJSONReplacementWithNothingToWriteIsLeftOutAndTheRestImports() throws {
        let result = try preview(##"[{"from":"new line","to":"\n"},{"from":"zib zab","to":"ZibZab"}]"##, .aqua, fileName: "replacements.json")
        #expect(result.additions == [rule("zib zab", "ZibZab")] && result.canImport)
        #expect(result.skippedNote == "Left out: 1 with no text to write.")
    }

    @Test func aquaTextWordWithATrailingTabIsAPlainWord() throws {
        let result = try preview("Kubernetes\t\n", .aqua, fileName: "a.txt")
        #expect(result.canImport && result.additions == [rule("Kubernetes")])
    }

    @Test(arguments: [DictionaryRule(heard: "GitHub", written: "GitHub"), DictionaryRule(heard: "git hub", written: "GitHub")])
    func aNameThatDiffersOnlyInCaseFromASavedSpellingIsAlreadySaved(saved: DictionaryRule) throws {
        for (source, name, text) in [
            (SpellingImportSource.wordList, "a.txt", "Github\nKubernetes\n"), (.aqua, "a.txt", "Github\nKubernetes\n"),
            (.wispr, "a.csv", "Github\nKubernetes\n"),
            (.fluidVoice, "a.json", #"{"customWords":["Github","Kubernetes"],"replacements":[]}"#),
        ] {
            let result = try preview(text, source, fileName: name, saved: [saved])
            #expect(result.canImport && result.additions == [rule("Kubernetes")], "\(source)")
            #expect(result.rows.map(\.status) == [.existing, .add], "\(source)")
        }
    }

    @Test func aLaterNameThatDiffersOnlyInCaseIsADuplicate() throws {
        let result = try preview("GitHub\nGithub\nKubernetes\n", .wordList)
        #expect(result.canImport && result.additions == [rule("GitHub"), rule("Kubernetes")])
        #expect(result.rows.map(\.status) == [.add, .duplicate, .add])
    }

    @Test func pairsStillConflictAndImportCSVKeepsItsExactRules() throws {
        let saved = [DictionaryRule(heard: "GitHub", written: "GitHub")]
        #expect(!(try preview("github\tGitLab\n", .aqua, fileName: "a.txt", saved: saved)).canImport)
        #expect(!(try preview("name\nGithub\n", .mouthtype, saved: saved)).canImport)
        let added = try preview("name\nGithub\n", .mouthtype, saved: [DictionaryRule(heard: "git hub", written: "GitHub")])
        #expect(added.additions == [rule("Github")])
        #expect(!(try preview("name\nGitHub\nGithub\n", .mouthtype)).canImport)
    }

    @Test @MainActor func editorPicksTheAquaReaderFromTheChosenFile() throws {
        let (dir, store) = try library()
        defer { try? FileManager.default.removeItem(at: dir) }
        let editor = SpellingEditor(store: store)
        let file = dir.appendingPathComponent("replacements.json")
        try Data(#"[{"from":"zib zab","to":"ZibZab"}]"#.utf8).write(to: file)
        editor.previewImport(fileURL: file, source: .aqua)
        #expect(editor.canImport && editor.importPreview?.additions == [rule("zib zab", "ZibZab")])
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
    }

    @Test(arguments: [
        // Skipped for a saved spelling in other capitals, then contradicted.
        ("kubernetes\nkubernetes\tK8s\n", "Kubernetes"),
        ("kubernetes\tK8s\nkubernetes\n", "Kubernetes"),
        // Skipped for an earlier name in the file, then contradicted.
        ("Zib Zab\nzib zab\nzib zab\tOther\n", nil),
    ])
    func aSkippedNameStillConflictsWithAPairThatContradictsIt(text: String, saved: String?) throws {
        let result = try preview(text, .aqua, fileName: "a.txt", saved: saved.map { [rule("cube", $0)] } ?? [])
        #expect(!result.canImport)
        #expect(result.rows.contains { $0.status == .invalid("Conflicts with another row in this file.") })
    }

    @Test func aPairThatAgreesWithASkippedNameButForCapitalsStillImports() throws {
        let result = try preview("kubernetes\nkubernetes\tKubernetes\n", .aqua, fileName: "a.txt", saved: [rule("cube", "Kubernetes")])
        #expect(result.canImport && result.additions == [rule("kubernetes", "Kubernetes")])
    }

    @Test(arguments: [
        #"{"customWords":["kubernetes"],"replacements":[{"from":["kubernetes"],"to":"Kubernetes"}]}"#,
        #"{"customWords":["KUBERNETES"],"replacements":[{"from":["kubernetes","cube ernetes"],"to":"Kubernetes"}]}"#,
    ])
    func aFluidVoiceWordAndItsOwnCapitalsCorrectionImportTheCorrection(json: String) throws {
        let result = try preview(json, .fluidVoice)
        #expect(result.canImport)
        #expect(result.rows.first?.status == .duplicate)
        #expect(result.additions.first == rule("kubernetes", "Kubernetes"))
        #expect(result.additions.allSatisfy { $0.written == "Kubernetes" })
    }

    @Test func twoCorrectionsThatDisagreeOnCapitalsStillConflict() throws {
        let json = #"{"customWords":["kubernetes"],"replacements":[{"from":["kubernetes"],"to":"Kubernetes"},{"from":["kubernetes"],"to":"KUBERNETES"}]}"#
        #expect(!(try preview(json, .fluidVoice)).canImport)
    }
}
