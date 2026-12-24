import CoreGraphics
import Foundation
import MouthtypeCore
import Testing

@testable import MouthtypeMac

@MainActor @Suite(.serialized) struct SettingsTransferTests {
    private typealias Fixture = SettingsTransferFixture

    private let controlOption = CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue

    private func json(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: Round trip

    @Test func everyPortableSettingRoundTripsFromANonDefaultValue() throws {
        let source = try Fixture()
        defer { source.tearDown() }
        let target = try Fixture()
        defer { target.tearDown() }
        source.changeEverything()
        try source.vocabulary.save(heard: "mouth type", written: "Mouthtype")
        try source.vocabulary.save(original: nil, rule: DictionaryRule(heard: "dry dock", written: "Drydock", starred: true))
        try source.phraseStore.save(original: nil, phrase: Snippet(trigger: "my address", expansion: "1 Main Street"))

        let changed = source.values()
        let clean = target.values()
        #expect(changed.count == PortableSettings.all.count)
        for setting in PortableSettings.all {
            #expect(changed[setting.name] != clean[setting.name], "\(setting.name) is still at its default")
        }

        let data = try SettingsTransferEngine.export(from: source.model, app: "9.9.9")
        target.preview(data)
        let plan = try #require(target.model.transfer.plan)
        #expect(plan.skipped == [])
        #expect(plan.unknown == 0)
        #expect(plan.changes.map(\.name) == PortableSettings.all.map(\.name))
        for change in plan.changes {
            #expect(!change.new.isEmpty)
            #expect(change.new != change.current, "\(change.name) reads the same before and after")
        }
        #expect(target.values() == clean)

        target.model.transfer.confirmImport()
        let result = try #require(target.model.transfer.result)
        #expect(result.notApplied == [])
        #expect(result.settings == PortableSettings.all.count)
        #expect(result.spellings == 2)
        #expect(result.phrases == 1)
        for setting in PortableSettings.all {
            #expect(target.values()[setting.name] == changed[setting.name], "\(setting.name) didn't arrive")
        }
        #expect(try target.vocabulary.allRules() == source.vocabulary.allRules())
        #expect(try target.phraseStore.all() == source.phraseStore.all())
        #expect(target.model.spellings?.items.count == 2)
        #expect(target.model.phrases?.items.count == 1)
        #expect(target.model.recordingMode == .toggle)
        #expect(target.model.skin == source.model.skin)
        #expect(target.model.shortcut == "F5")

        target.preview(data)
        let again = try #require(target.model.transfer.plan)
        #expect(again.isEmpty)
        #expect(again.alreadySaved == 3)
        #expect(!target.model.transfer.canImport)
    }

    @Test func importRunsTheCallbacksTheRunningAppListensTo() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        var shortcuts: [DictationShortcut?] = []
        var speakers: [Bool] = []
        fixture.model.applyImportedShortcut = {
            shortcuts.append($0)
            return nil
        }
        fixture.model.applyImportedSpeakers = {
            speakers.append($0)
            return "Finish the file transcription first."
        }
        fixture.preview(
            try Fixture.file(settings: [
                "shortcut.dictation": ["keyCode": 96, "modifiers": 0, "keyName": "F5"], "files.identifySpeakers": true,
            ]))
        fixture.model.transfer.confirmImport()
        #expect(shortcuts == [DictationShortcut(keyCode: 96, modifiers: 0, keyName: "F5")])
        #expect(speakers == [true])
        let result = try #require(fixture.model.transfer.result)
        #expect(result.settings == 1)
        #expect(result.notApplied == [.init(label: "Identify speakers", reason: "Finish the file transcription first.")])
    }

    @Test func theFileIsPrettySortedAndCarriesNothingElse() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        fixture.changeEverything()
        fixture.defaults.set(true, forKey: AutomationRouter.enabledKey)
        fixture.defaults.set("secret-device-uid", forKey: DefaultsQuietMuteMarker.key)
        let data = try SettingsTransferEngine.export(from: fixture.model, app: "9.9.9")
        let text = try #require(String(data: data, encoding: .utf8))
        let root = try json(data)
        #expect(Set(root.keys) == ["format", "version", "app", "settings", "dictionary", "phrases"])
        #expect(root["format"] as? String == "mouthtype.settings")
        #expect(root["version"] as? Int == 1)
        #expect(root["app"] as? String == "9.9.9")
        let names = try #require(root["settings"] as? [String: Any]).keys
        #expect(Set(names) == Set(PortableSettings.all.map(\.name)))
        #expect(!text.contains("secret-device-uid"))
        #expect(!text.contains(AutomationRouter.enabledKey))
        #expect(text.hasPrefix("{\n"))
        let order = ["\"app\" :", "\"dictionary\" :", "\"format\" :", "\"phrases\" :", "\"settings\" :", "\"version\" :"]
        let positions = try order.map { try #require(text.range(of: $0)).lowerBound }
        #expect(positions == positions.sorted())
    }

    @Test func theDefaultNameCarriesTheDate() throws {
        let zone = try #require(TimeZone(identifier: "UTC"))
        #expect(SettingsFile.defaultName(on: Date(timeIntervalSince1970: 1_798_070_400), timeZone: zone) == "Mouthtype Settings 2026-12-24.json")
    }

    @Test func exportWritesTheFileAndSaysSo() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let url = fixture.directory.appendingPathComponent("out.json")
        fixture.model.transfer.export(to: url)
        #expect(fixture.model.transfer.exportMessage == "Saved out.json.")
        #expect(try SettingsFile.parse(Data(contentsOf: url)).settings.count > 0)
        fixture.model.transfer.previewImport(fileURL: url)
        #expect(fixture.model.transfer.plan?.isEmpty == true)
        fixture.model.transfer.export(to: fixture.directory.appendingPathComponent("missing/out.json"))
        #expect(fixture.model.transfer.exportMessage?.hasPrefix("Could not export: ") == true)
    }

    // MARK: Refusals

    @Test func filesThatArentUsableAreRefusedWithAPlainMessageAndNoChange() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let before = fixture.saved as NSDictionary
        let row: [String: Any] = ["heard": "a", "written": "b"]
        let tooMany = Array(repeating: row, count: SpellingCSV.maximumRows + 1)
        let large = Data(repeating: 0x20, count: SettingsFile.maximumBytes + 1)
        let cases: [(Data, String)] = [
            (Data("not json".utf8), "This file isn't valid JSON."),
            (Data(), "This file isn't valid JSON."),
            (Data("[1]".utf8), "This isn't a Mouthtype settings file."),
            (Data(#"{"format":"other","version":1}"#.utf8), "This isn't a Mouthtype settings file."),
            (Data(#"{"format":"mouthtype.settings"}"#.utf8), "This isn't a Mouthtype settings file."),
            (Data(#"{"format":"mouthtype.settings","version":"1"}"#.utf8), "This isn't a Mouthtype settings file."),
            (Data(#"{"format":"mouthtype.settings","version":1,"settings":[]}"#.utf8), "This isn't a Mouthtype settings file."),
            (Data(#"{"format":"mouthtype.settings","version":1,"phrases":{}}"#.utf8), "This isn't a Mouthtype settings file."),
            (
                Data(#"{"format":"mouthtype.settings","version":2,"settings":{"recording.sounds":false}}"#.utf8),
                "This file was made by a newer version of Mouthtype. Update Mouthtype, then import it."
            ),
            (large, "Choose a settings file of 5 MiB or smaller."),
            (try Fixture.file(dictionary: tooMany), "This file has more than 5,000 spellings."),
            (try Fixture.file(phrases: tooMany), "This file has more than 5,000 phrases."),
        ]
        for (data, message) in cases {
            fixture.preview(data)
            #expect(fixture.model.transfer.error == message)
            #expect(fixture.model.transfer.plan == nil)
            #expect(!fixture.model.transfer.canImport)
            fixture.model.transfer.confirmImport()
            #expect(fixture.model.transfer.result == nil)
        }
        let file = fixture.directory.appendingPathComponent("large.json")
        try large.write(to: file)
        fixture.model.transfer.previewImport(fileURL: file)
        #expect(fixture.model.transfer.error == "Choose a settings file of 5 MiB or smaller.")
        #expect(fixture.saved as NSDictionary == before)
        #expect(try fixture.vocabulary.allRules().isEmpty)
    }

    @Test func unknownNamesAreCountedAndBadValuesAreListedNotCoerced() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        fixture.preview(
            try Fixture.file(settings: [
                "from.a.later.app": 1, "another.one": "x", "recording.sounds": 0, "cleanup.removeFillers": "false", "pill.size": "huge",
                "input.recordingMode": 1, "language.autoDetect": [String](), "cleanup.instructions": String(repeating: "a", count: 600),
                "delivery.typedApps": ["not a bundle"], "delivery.splitPasteTerminals": ["test.other"],
                "style.appRules": ["apps": [["bundleID": "test.a", "appName": "A", "level": "loud"]], "websites": [Any]()],
                "style.contexts": ["work": ["removed": [String](), "apps": [Any](), "sites": ["Not A Domain"]]],
                "text.font": ["choice": "custom"], "translation.target": "not a language", "pill.position": "top",
            ]))
        let plan = try #require(fixture.model.transfer.plan)
        #expect(plan.unknown == 2)
        #expect(plan.changes.map(\.name) == ["pill.position"])
        #expect(
            Set(plan.skipped.map(\.label)) == [
                "Recording sounds", "Remove fillers", "Pill size", "Recording behavior", "Auto-detect languages", "Instructions for every app",
                "Type instead of paste", "Split long pastes in these terminals", "App and website rules", "Style contexts", "Text font",
                "Translate to",
            ])
        #expect(plan.skipped.allSatisfy { $0.reason == "The value in the file isn't valid." })
    }

    @Test func everySettingRefusesAValueOfTheWrongType() throws {
        for setting in PortableSettings.all {
            #expect(setting.validate(.int(987_654)) == nil, "\(setting.name) took a number")
            #expect(setting.validate(.object(["nope": .int(1)])) == nil, "\(setting.name) took an object")
        }
    }

    @Test func namingAnExcludedSettingChangesNothing() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        var settings: [String: Any] = [:]
        for key in PortableSettings.excluded.keys { settings[key] = true }
        #expect(PortableSettings.excluded.keys.allSatisfy { PortableSettings.named($0) == nil })
        let before = fixture.saved as NSDictionary
        fixture.preview(try Fixture.file(settings: settings))
        #expect(fixture.model.transfer.plan?.unknown == settings.count)
        #expect(!fixture.model.transfer.canImport)
        fixture.model.transfer.confirmImport()
        #expect(fixture.saved as NSDictionary == before)

        settings["app.easyReader"] = true
        fixture.preview(try Fixture.file(settings: settings))
        fixture.model.transfer.confirmImport()
        #expect(fixture.model.transfer.result?.settings == 1)
        for key in PortableSettings.excluded.keys { #expect(fixture.saved[key] == nil, "\(key) was written") }
    }

    // MARK: Spellings and phrases

    @Test func spellingsAndPhrasesOnlyAddAndSavedOnesWin() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        try fixture.vocabulary.save(heard: "mouth type", written: "Mouthtype")
        try fixture.vocabulary.save(heard: "priya", written: "Priya")
        try fixture.phraseStore.save(original: nil, phrase: Snippet(trigger: "my address", expansion: "1 Main Street"))
        try fixture.phraseStore.save(original: nil, phrase: Snippet(trigger: "sign off", expansion: "Thanks"))
        fixture.model.spellings?.reload()
        fixture.preview(
            try Fixture.file(
                dictionary: [
                    ["heard": "Mouth  Type", "written": "Mouthtype"], ["heard": "Priya", "written": "Prya", "starred": true],
                    ["heard": "dry dock", "written": "Drydock", "starred": true], ["heard": "dry dock", "written": "Dry Dock"],
                    ["heard": "dry dock", "written": "Drydock"], ["heard": "", "written": "Nothing"], ["heard": 3], ["heard": "new one", "written": "New One"],
                ],
                phrases: [
                    ["trigger": "My Address", "expansion": "2 Side Street"], ["trigger": "sign off", "expansion": "Thanks"],
                    ["trigger": "booking link", "expansion": "https://example.com"], ["trigger": "booking link", "expansion": "other"],
                    ["trigger": "", "expansion": "x"], ["trigger": "half"],
                ]))
        let plan = try #require(fixture.model.transfer.plan)
        #expect(plan.spellings.map(\.heard) == ["dry dock", "new one"])
        #expect(plan.spellings.map(\.starred) == [true, false])
        #expect(plan.phrases.map(\.trigger) == ["booking link"])
        #expect(plan.alreadySaved == 3)
        #expect(plan.kept.map(\.label) == ["Priya", "My Address"])
        #expect(
            plan.skipped.map(\.label) == ["Spelling 4", "Spelling 6", "Spelling 7", "Phrase 4", "Phrase 5", "Phrase 6"])
        fixture.model.transfer.confirmImport()
        #expect(fixture.model.transfer.result?.spellings == 2)
        let rules = try fixture.vocabulary.allRules()
        #expect(rules.first { $0.heard == "priya" }?.written == "Priya")
        #expect(rules.first { $0.heard == "dry dock" }?.starred == true)
        #expect(rules.count == 4)
        #expect(try fixture.phraseStore.all().first { $0.trigger == "my address" }?.expansion == "1 Main Street")
        #expect(try fixture.phraseStore.all().count == 3)
    }

    @Test func aDictionaryThatCantBeSavedAppliesNothing() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        try fixture.vocabulary.save(heard: "priya", written: "Priya")
        fixture.preview(
            try Fixture.file(
                settings: ["app.easyReader": true], dictionary: [["heard": "new", "written": "New"]],
                phrases: [["trigger": "sign off", "expansion": "Thanks"]]))
        fixture.setWritable(false, fixture.dictionaryFolder)
        let before = fixture.saved as NSDictionary
        fixture.model.transfer.confirmImport()
        #expect(fixture.model.transfer.result == nil)
        #expect(fixture.model.transfer.error?.hasPrefix("Nothing was imported into your settings.") == true)
        #expect(fixture.saved as NSDictionary == before)
        #expect(try fixture.vocabulary.allRules().count == 1)
        #expect(try fixture.phraseStore.all().isEmpty)
    }

    @Test(arguments: [true, false]) func phrasesThatCantBeSavedTakeTheNewSpellingsBackOut(hadDictionary: Bool) throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        if hadDictionary { try fixture.vocabulary.save(heard: "priya", written: "Priya") }
        let url = fixture.dictionaryFolder.appendingPathComponent("dictionary.json")
        let contents = try? Data(contentsOf: url)
        fixture.preview(
            try Fixture.file(
                settings: ["app.easyReader": true], dictionary: [["heard": "new", "written": "New"]],
                phrases: [["trigger": "sign off", "expansion": "Thanks"]]))
        fixture.setWritable(false, fixture.phrasesFolder)
        fixture.model.transfer.confirmImport()
        #expect(fixture.model.transfer.result == nil)
        #expect(fixture.model.transfer.error != nil)
        #expect(!fixture.model.easyReader)
        #expect((try? Data(contentsOf: url)) == contents)
        #expect(try fixture.vocabulary.allRules().count == (hadDictionary ? 1 : 0))
    }

    @Test func anUnreadableDictionaryBlocksTheWholeImport() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        try Data("broken".utf8).write(to: fixture.dictionaryFolder.appendingPathComponent("dictionary.json"))
        fixture.preview(try Fixture.file(settings: ["app.easyReader": true], dictionary: [["heard": "new", "written": "New"]]))
        #expect(fixture.model.transfer.plan?.problem != nil)
        #expect(!fixture.model.transfer.canImport)
        fixture.model.transfer.confirmImport()
        #expect(!fixture.model.easyReader)
    }

    // MARK: Stale previews, busy states and clashes

    @Test func aPreviewThatHasGoneStaleIsShownAgainBeforeAnythingApplies() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let data = try Fixture.file(
            settings: ["app.easyReader": true, "pill.position": "top"], dictionary: [["heard": "new", "written": "New"]],
            phrases: [["trigger": "sign off", "expansion": "Thanks"]])
        fixture.preview(data)
        let changes: [() throws -> Void] = [
            { fixture.model.setPillPosition(.top) },
            { try fixture.vocabulary.save(heard: "priya", written: "Priya") },
            { try fixture.phraseStore.save(original: nil, phrase: Snippet(trigger: "other", expansion: "x")) },
        ]
        for change in changes {
            try change()
            fixture.model.transfer.confirmImport()
            #expect(fixture.model.transfer.result == nil)
            #expect(fixture.model.transfer.notice != nil)
            #expect(!fixture.model.easyReader)
        }
        #expect(fixture.model.transfer.plan?.changes.map(\.name) == ["app.easyReader"])
        fixture.model.transfer.confirmImport()
        #expect(fixture.model.transfer.result != nil)
        #expect(fixture.model.easyReader)
        #expect(try fixture.vocabulary.allRules().count == 2)
        #expect(try fixture.phraseStore.all().count == 2)
    }

    @Test func nothingImportsWhileTheAppIsBusyOrADraftIsUnsaved() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        var busy: String? = "Finish or cancel the current dictation first."
        fixture.model.importBlocker = { busy }
        let spellings = try #require(fixture.model.spellings)
        let phrases = try #require(fixture.model.phrases)
        fixture.preview(try Fixture.file(settings: ["app.easyReader": true]))
        #expect(fixture.model.transfer.blocked == busy)
        func refused(_ reason: String) {
            fixture.model.transfer.confirmImport()
            #expect(fixture.model.transfer.blocked == reason)
            #expect(fixture.model.transfer.result == nil)
            #expect(!fixture.model.easyReader)
        }
        refused("Finish or cancel the current dictation first.")
        busy = nil
        spellings.newSpelling()
        spellings.written = "Draft"
        refused("Save or discard the spelling you're editing first.")
        spellings.written = ""
        phrases.newPhrase()
        phrases.trigger = "draft"
        refused("Save or discard the phrase you're editing first.")
        phrases.trigger = ""
        fixture.model.transfer.confirmImport()
        #expect(fixture.model.transfer.blocked == nil)
        #expect(fixture.model.easyReader)
    }

    @Test func theAppSaysWhyItIsBusy() {
        func reason(
            _ phase: DictationController.Phase? = .idle, reserved: Bool = false, voiceEdit: Bool = false, recovering: Bool = false,
            terminating: Bool = false
        ) -> String? {
            AppDelegate.importBlockReason(
                dictationPhase: phase, startReserved: reserved, voiceEditActive: voiceEdit, recovering: recovering, terminating: terminating)
        }
        #expect(reason() == nil)
        #expect(reason(nil) == nil)
        #expect(reason(.recording) == "Finish or cancel the current dictation first.")
        #expect(reason(.processing) == "Finish or cancel the current dictation first.")
        #expect(reason(reserved: true) == "Finish or cancel the current dictation first.")
        #expect(reason(voiceEdit: true) == "Finish the voice edit first.")
        #expect(reason(recovering: true) == "Wait for the recovery to finish.")
        #expect(reason(terminating: true) == "Mouthtype is closing.")
    }

    private func clashPlan(_ fixture: Fixture, _ settings: [String: Any]) throws -> SettingsImportPlan {
        fixture.preview(try Fixture.file(settings: settings))
        return try #require(fixture.model.transfer.plan)
    }

    private var formalCombo: [String: Any] { ["keyCode": 3, "modifiers": Int(controlOption), "keyName": "F"] }

    @Test func aFileShortcutThatClashesWithASavedOneIsSkipped() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        ShortcutSettings.save(DictationShortcut(keyCode: 3, modifiers: controlOption, keyName: "F"), in: fixture.defaults)
        let plan = try clashPlan(fixture, ["shortcut.tone.formal": "controlOption", "shortcut.tone.casual": "controlOption"])
        #expect(plan.changes.map(\.name) == ["shortcut.tone.casual"])
        #expect(plan.skipped.map(\.label) == ["Formal shortcut"])
        #expect(plan.skipped.first?.reason.contains("dictation shortcut") == true)
    }

    @Test func aFileDictationShortcutThatClashesWithASavedOneIsSkipped() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        fixture.model.setToneShortcut(.controlOption, for: .formal)
        let plan = try clashPlan(fixture, ["shortcut.dictation": formalCombo])
        #expect(plan.changes.isEmpty)
        #expect(plan.skipped == [.init(label: "Shortcut", reason: "\u{2303}\u{2325}F clashes with the Formal tone shortcut.")])
    }

    @Test func shortcutsAreCheckedAgainstWhatTheFileLeavesBehind() throws {
        let freed = try Fixture()
        defer { freed.tearDown() }
        freed.model.setToneShortcut(.controlOption, for: .formal)
        _ = try clashPlan(freed, ["shortcut.dictation": formalCombo, "shortcut.tone.formal": "off"])
        freed.model.transfer.confirmImport()
        #expect(freed.model.transfer.result?.notApplied == [])
        #expect(ShortcutSettings.load(freed.defaults)?.keyCode == 3)
        #expect(ToneShortcut.current(.formal, in: freed.defaults) == .off)

        let both = try Fixture()
        defer { both.tearDown() }
        let plan = try clashPlan(both, ["shortcut.dictation": formalCombo, "shortcut.tone.formal": "controlOption"])
        #expect(plan.changes.map(\.name) == ["shortcut.dictation"])
        #expect(plan.skipped.map(\.label) == ["Formal shortcut"])
    }

    // MARK: Key coverage

    /// Quoted text that the scan below matches but that isn't a defaults key.
    private static let notDefaultsKeys: Set<String> = ["--hotkey-log", "mouthtype.OffPool.flag", "key:"]

    /// Every defaults key the app declares, read out of its source, and the fixed part of each computed one.
    private func declaredKeys() throws -> (keys: Set<String>, prefixes: Set<String>) {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources")
        let declaration = /\b(?:let|var)\s+\w*[Kk]ey\w*(?:\s*:\s*String)?\s*=\s*"([^"\n]*)"/
        let computed = /(?:\bfunc\s+\w*[Kk]ey\w*\([^)]*\)\s*->\s*String|\bvar\s+\w*[Kk]ey\w*\s*:\s*String)\s*\{\s*(?:return\s+)?"([^"\n]*)"/
        let direct =
            /(?:@AppStorage\(|(?:defaults|UserDefaults\.standard|preferences)\??\.\w+\([^)\n]*forKey:)\s*"([^"\n]*)"/
        let namespace = /\benum\s+Keys?\b[^{\n]*\{([^}]*)\}/
        let member = /\bstatic\s+let\s+\w+\s*=\s*"([^"\n]*)"/
        var keys = Set<String>()
        var prefixes = Set<String>()
        for target in ["MouthtypeMac", "MouthtypeCore"] {
            let files = try #require(FileManager.default.enumerator(at: sources.appending(path: target), includingPropertiesForKeys: nil))
            for case let url as URL in files where url.pathExtension == "swift" {
                let text = try String(contentsOf: url, encoding: .utf8)
                for match in text.matches(of: direct) { keys.insert(String(match.1)) }
                for block in text.matches(of: namespace) {
                    for match in block.1.matches(of: member) { keys.insert(String(match.1)) }
                }
                for match in text.matches(of: declaration) + text.matches(of: computed) {
                    let literal = String(match.1)
                    guard let interpolation = literal.range(of: "\\(") else {
                        keys.insert(literal)
                        continue
                    }
                    // A string that opens with a value is a cache or ledger key, not a namespace of settings.
                    if interpolation.lowerBound != literal.startIndex { prefixes.insert(String(literal[..<interpolation.lowerBound])) }
                }
            }
        }
        return (keys.subtracting(Self.notDefaultsKeys), prefixes)
    }

    @Test func everyDeclaredKeyIsEitherPortableOrExcluded() throws {
        let portable = Set(PortableSettings.all.flatMap(\.keys))
        let excluded = Set(PortableSettings.excluded.keys)
        let listed = portable.union(excluded)
        let declared = try declaredKeys()
        #expect(declared.keys.count > 70, "the scan found only \(declared.keys.count) keys")
        #expect(declared.prefixes == ["toneShortcut.", "achievements.count."])
        #expect(declared.keys.subtracting(listed).isEmpty, "add to PortableSettings: \(declared.keys.subtracting(listed).sorted())")
        #expect(portable.intersection(excluded).isEmpty)
        for prefix in declared.prefixes { #expect(listed.contains { $0.hasPrefix(prefix) }) }
        let stale = listed.subtracting(declared.keys).filter { key in !declared.prefixes.contains { key.hasPrefix($0) } }
        #expect(stale.isEmpty, "no longer declared: \(stale.sorted())")
        #expect(Set(PortableSettings.all.map(\.name)).count == PortableSettings.all.count)
    }

    @Test func everyKeyTheSettersWriteIsListed() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        fixture.changeEverything()
        let listed = Set(PortableSettings.all.flatMap(\.keys)).union(PortableSettings.excluded.keys)
        #expect(Set(fixture.saved.keys).subtracting(listed).isEmpty, "\(Set(fixture.saved.keys).subtracting(listed).sorted())")
    }
}
