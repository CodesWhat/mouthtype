import AppKit
import CoreGraphics
import Darwin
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
            #expect(!change.details.isEmpty || change.new != change.current, "\(change.name) reads the same before and after")
            #expect(!"\(change.current)\(change.new)\(change.details)".contains("(changed)"))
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

        target.preview(data)
        let again = try #require(target.model.transfer.plan)
        #expect(again.isEmpty)
        #expect(again.alreadySaved == 3)
        #expect(!target.model.transfer.canImport)
    }

    @Test func anImportWhileAnotherProgramHasTheLibraryChangesNothing() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        try fixture.vocabulary.save(heard: "a", written: "A")
        fixture.preview(try Fixture.file(settings: ["pill.size": "large"], dictionary: [["heard": "b", "written": "B"]]))
        let size = fixture.model.pillSize
        let folder = fixture.vocabulary.url.deletingLastPathComponent()
        let descriptor = open(folder.appendingPathComponent(LibraryLock.fileName).path, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR)
        #expect(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
        fixture.model.transfer.confirmImport()
        close(descriptor)
        #expect(fixture.model.transfer.error == "Your settings weren't changed. Another program is changing your library. Try again.")
        #expect(fixture.model.transfer.result == nil && fixture.model.pillSize == size)
        #expect(try fixture.vocabulary.allRules().map(\.heard) == ["a"])
        fixture.model.transfer.confirmImport()
        #expect(fixture.model.transfer.result?.spellings == 1 && fixture.model.pillSize == .large)
    }

    /// A part's family is trimmed as it's saved, and the text font's is kept as the file has it.
    @Test func aFontFamilyWithSpacesAroundItStillImports() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let font = ["choice": "custom", "family": "Menlo "]
        fixture.preview(try Fixture.file(settings: ["text.font": font, "text.roleFonts": ["heading": "Menlo "]]))
        #expect(fixture.model.transfer.plan?.skipped == [])
        fixture.model.transfer.confirmImport()
        #expect(fixture.model.transfer.result?.notApplied == [])
        #expect(TextFontPreference.current(fixture.defaults) == .custom("Menlo "))
        #expect(TextFontOverrides.load(fixture.defaults).families == [.heading: "Menlo"])
    }

    @Test func pillSizeImportsSmallAndStillReadsOlderFiles() throws {
        for (value, size) in [("small", PillSize.small), ("standard", .standard), ("large", .large)] {
            let fixture = try Fixture()
            defer { fixture.tearDown() }
            fixture.preview(try Fixture.file(settings: ["pill.size": value]))
            let plan = try #require(fixture.model.transfer.plan)
            #expect(plan.skipped == [] && plan.changes.map(\.name) == ["pill.size"])
            fixture.model.transfer.confirmImport()
            #expect(fixture.model.pillSize == size)
            #expect(PortableSettings.all.first { $0.name == "pill.size" }?.read(fixture.defaults) == .string(value))
        }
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
        for key in PortableSettings.excluded.keys where key != TypingBaselinePreference.key { settings[key] = true }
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

    @Test(arguments: [false, true], [40.0, 77.0])
    func importsVersion014SettingsWithRetiredKeys(hidden: Bool, speed: Double) throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let earned = ["first_words": "2026-10-01"]
        fixture.defaults.set(earned, forKey: AchievementStore.earnedKey)
        fixture.defaults.set(["first_words"], forKey: AchievementStore.seenKey)
        let data = Data(
            """
            {
              "format": "mouthtype.settings", "version": 1, "app": "0.14.0",
              "settings": {
                "app.advancedOptions": false,
                "trophies.achievements": true,
                "trophies.hideShelf": \(hidden),
                "typingBaselineWPM": \(speed),
                "cleanup.defaultTone": {
                  "capitalisation": "lowercase", "endingPunctuation": "keep", "excited": true
                }
              }
            }
            """.utf8)
        fixture.preview(data)
        let plan = try #require(fixture.model.transfer.plan)
        #expect(fixture.model.transfer.error == nil)
        #expect(plan.unknown == 0 && plan.skipped.isEmpty)
        #expect(TypingBaselinePreference.current(fixture.defaults) == 40)
        fixture.model.transfer.confirmImport()
        #expect(fixture.model.transfer.error == nil && fixture.model.transfer.result?.notApplied == [])
        #expect(fixture.model.stats.achievements.isEnabled == !hidden)
        #expect(TypingBaselinePreference.current(fixture.defaults) == speed)
        #expect(fixture.defaults.object(forKey: TypingBaselinePreference.key) as? Double == speed)
        #expect(fixture.model.cleanup.style == StyleOptions(capitalisation: .lowercase, endingPunctuation: .keep, excited: true))
        let store = AchievementStore(defaults: fixture.defaults)
        #expect(store.earned == earned && store.seen == ["first_words"])

        let removed: Set<String> = ["app.advancedOptions", "trophies.hideShelf", "typingBaselineWPM"]
        let exported = try SettingsFile.parse(SettingsTransferEngine.export(from: fixture.model))
        #expect(removed.isDisjoint(with: exported.settings.keys))
        #expect(removed.isDisjoint(with: SettingsSync.settings.map(\.name)))
        #expect(exported.settings["trophies.achievements"] == .bool(!hidden))
        #expect(exported.settings["cleanup.defaultTone"] != nil)
    }

    /// A build before release could save a second-key choice. A file or defaults still holding it change nothing.
    @Test(arguments: [false, true])
    func aFileNamingARemovedSettingIsIgnored(leftInDefaults: Bool) throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        if leftInDefaults { fixture.defaults.set("f13", forKey: "triggerKey") }
        fixture.preview(try Fixture.file(settings: ["input.triggerKey": "f13", "triggerKey": "f13", "app.easyReader": true]))
        #expect(fixture.model.transfer.plan?.unknown == 2)
        fixture.model.transfer.confirmImport()
        #expect(fixture.model.transfer.result?.settings == 1)
        #expect(fixture.model.easyReader)
        #expect(fixture.saved["input.triggerKey"] == nil)
        #expect(fixture.saved["triggerKey"] as? String == (leftInDefaults ? "f13" : nil))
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
        #expect(fixture.model.transfer.error?.hasPrefix("Your settings weren't changed.") == true)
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

    /// The rollback runs under the lock the import already holds. Taking it again would wait it out and leave the spellings.
    @Test(arguments: [true, false]) func oneFolderRollsBackTheSpellingsUnderItsOneLock(hadDictionary: Bool) throws {
        let fixture = try Fixture(sharingFolder: true)
        defer { fixture.tearDown() }
        if hadDictionary { try fixture.vocabulary.save(heard: "priya", written: "Priya") }
        try fixture.phraseStore.save(original: nil, phrase: Snippet(trigger: "kept", expansion: "K"))
        let contents = try? Data(contentsOf: fixture.vocabulary.url)
        fixture.preview(
            try Fixture.file(dictionary: [["heard": "new", "written": "New"]], phrases: [["trigger": "sign off", "expansion": "Thanks"]]))
        // Read but not replaced, while the folder still takes the spellings.
        let phrases = fixture.phraseStore.url.path
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: phrases)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: phrases) }
        fixture.model.transfer.confirmImport()
        #expect(fixture.model.transfer.result == nil)
        let error = try #require(fixture.model.transfer.error)
        #expect(!error.contains("but the new spellings were"), "\(error)")
        #expect((try? Data(contentsOf: fixture.vocabulary.url)) == contents)
        #expect(try fixture.phraseStore.all().map(\.trigger) == ["kept"])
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
            shortcutOpen: Bool = false, terminating: Bool = false
        ) -> String? {
            AppDelegate.importBlockReason(
                dictationPhase: phase, startReserved: reserved, voiceEditActive: voiceEdit, recovering: recovering,
                recordingShortcut: shortcutOpen, terminating: terminating)
        }
        #expect(reason() == nil)
        #expect(reason(nil) == nil)
        #expect(reason(.recording) == "Finish or cancel the current dictation first.")
        #expect(reason(.processing) == "Finish or cancel the current dictation first.")
        #expect(reason(reserved: true) == "Finish or cancel the current dictation first.")
        #expect(reason(voiceEdit: true) == "Finish the voice edit first.")
        #expect(reason(recovering: true) == "Wait for the recovery to finish.")
        #expect(reason(shortcutOpen: true) == "Finish changing the shortcut first.")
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

    // MARK: The preview shows everything

    @Test func appAndWebsiteRulesAreListedAsAddedRemovedAndChangedInFull() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let long = String(repeating: "Write in full sentences. ", count: 18) + "The end."
        fixture.model.updateAppStyles {
            try $0.set(bundleID: "test.same", appName: "Same", style: nil, level: .off)
            try $0.set(bundleID: "test.editor", appName: "Editor", style: StylePreset.casual.options, level: .light, instructions: "Short.")
            try $0.set(bundleID: "test.gone", appName: "Gone", style: nil, level: .off)
        }
        fixture.preview(
            try Fixture.file(settings: [
                "style.appRules": [
                    "apps": [
                        ["bundleID": "test.same", "appName": "Same", "level": "off"],
                        [
                            "bundleID": "test.editor", "appName": "Editor", "capitalisation": "sentence", "endingPunctuation": "keep",
                            "level": "light", "instructions": "Short.",
                        ],
                    ],
                    "websites": [["domain": "example.org", "level": "medium", "instructions": long]],
                ]
            ]))
        let change = try #require(fixture.model.transfer.plan?.changes.first)
        let formal = StylePreset.formal.title
        let casual = StylePreset.casual.title
        #expect(
            change.details == [
                "Change app Editor (test.editor): tone \(casual) \u{2192} \(formal), cleanup \(CleanupLevel.light.title), instructions \u{201C}Short.\u{201D}",
                "Add website example.org: tone Default, cleanup \(CleanupLevel.medium.title), instructions \u{201C}\(long)\u{201D}",
                "Remove app Gone (test.gone): tone Default, cleanup \(CleanupLevel.off.title), instructions None",
            ])
    }

    @Test func styleContextsAreListedByWhatTheyGainAndLose() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        fixture.model.updateAppStyles {
            $0.contexts.addApp(.work, bundleID: "test.old", appName: "Old")
            $0.contexts.addSite(.work, domain: "old.example")
        }
        fixture.preview(
            try Fixture.file(settings: [
                "style.contexts": [
                    "work": [
                        "tone": "formal", "level": "light", "removed": ["app:com.tinyspeck.slackmacgap", "key:com.microsoft.teams"],
                        "apps": [["bundleID": "test.new", "appName": "New"]], "sites": ["new.example"],
                    ]
                ]
            ]))
        let change = try #require(fixture.model.transfer.plan?.changes.first)
        let work = StyleContextID.work.title
        let expected = [
            "tone \(StylePreset.casual.title) \u{2192} \(StylePreset.formal.title), cleanup Same as everywhere \u{2192} \(CleanupLevel.light.title)",
            "add app New (test.new)", "remove app Old (test.old)", "add website new.example", "remove website old.example",
            "take out built-in Slack", "take out built-in Microsoft Teams (com.microsoft.teams)",
        ]
        #expect(change.details == expected.map { "\(work): \($0)" })
    }

    @Test func aNewFallbackLanguageOrOrderIsSaid() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        fixture.model.setAutoDetectLanguages([.english, .french])
        func details(_ codes: [String]) throws -> [String] {
            fixture.preview(try Fixture.file(settings: ["language.autoDetect": codes]))
            return try #require(fixture.model.transfer.plan?.changes.first).details
        }
        #expect(try details(["fr", "en", "de"]) == ["Add German", "New order: French, English, German"])
        #expect(try details(["de", "en", "fr"]) == ["Add German", "New order: German, English, French"])
        #expect(try details(["en", "de", "fr"]) == ["Add German"])
        #expect(try details(["fr"]) == ["Remove English", "New order: French"])
        #expect(try details(["fr", "en"]) == ["Now: English, French", "New: French, English"])
    }

    @Test func charactersThatHideOrReorderAreShownAsEscapes() {
        #expect(ShownText.line("Safe\u{202E}txt.exe") == "Safe\\u{202E}txt.exe")
        #expect(ShownText.line("a\u{200B}b\u{2028}c\u{2029}d\u{7}e\tf") == "a\\u{200B}b\\u{2028}c\\u{2029}d\\u{7}e\tf")
        #expect(ShownText.block("Be brief.\u{E0041}\u{E007F}") == "Be brief.\\u{E0041}\\u{E007F}")
        #expect(ShownText.line("one\ntwo\r\nthree\rfour") == "one\u{23CE}two\u{23CE}three\\u{D}four")
        #expect(ShownText.block("one\ntwo\r\nthree") == "one\ntwo\nthree")
        // Joined emoji, a joined script, and the three flags spelled with tags.
        let england = "\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}"
        let plain = "👩‍👩‍👧 🏳️‍🌈 🇫🇷 می\u{200C}خواهم \(england)"
        #expect(ShownText.line(plain) == plain)
        #expect(ShownText.line(plain + "\u{202E}") == plain + "\\u{202E}")
        // A black flag followed by any other tags can be hiding text: the flag stays and the tags are written out.
        #expect(ShownText.line("\u{1F3F4}\u{E0068}\u{E0069}\u{E007F}") == "\u{1F3F4}\\u{E0068}\\u{E0069}\\u{E007F}")
    }

    @Test(arguments: [
        "\u{34F}", "\u{115F}", "\u{1160}", "\u{17B4}", "\u{180B}", "\u{2065}", "\u{3164}", "\u{FE00}", "\u{FE0F}", "\u{FFA0}",
        "\u{FFF0}", "\u{E0100}", "\u{E0FFF}", "\u{200C}", "\u{200D}",
    ])
    func everyInvisibleCharacterInPlainTextIsEscaped(_ invisible: String) throws {
        let code = String(try #require(invisible.unicodeScalars.first).value, radix: 16, uppercase: true)
        #expect(ShownText.line("a\(invisible)b") == "a\\u{\(code)}b")
        #expect(ShownText.line("\(invisible)b") == "\\u{\(code)}b")
    }

    @Test func joinersAndSelectorsStayOnlyWhereTheyChangeACharacter() {
        let kept = [
            // Selectors on emoji, a keycap, a CJK ideograph, a math sign and a Mongolian letter.
            "\u{2764}\u{FE0F}", "\u{A9}\u{FE0F}", "\u{203C}\u{FE0F}", "1\u{FE0F}\u{20E3}", "\u{8FBB}\u{E0100}", "\u{2205}\u{FE00}",
            "\u{1820}\u{180B}",
            // Joiners in emoji and in Persian, Devanagari, Malayalam and Sinhala.
            "\u{1F468}\u{200D}\u{2764}\u{FE0F}\u{200D}\u{1F468}", "\u{1F469}\u{1F3FD}\u{200D}\u{1F4BB}",
            "\u{915}\u{94D}\u{200C}\u{937}", "\u{915}\u{94D}\u{200D}\u{937}", "\u{D28}\u{D4D}\u{200D}", "\u{DC1}\u{DCA}\u{200D}\u{DBB}",
        ]
        for text in kept { #expect(ShownText.line(text).unicodeScalars.elementsEqual(text.unicodeScalars), "\(text.debugDescription)") }
        // A Persian ending after a Latin acronym or a digit, and the grapheme joiner between two Hebrew points.
        for text in ["PDF\u{200C}\u{647}\u{627}", "5\u{200C}\u{627}\u{645}", "\u{5D1}\u{5B7}\u{34F}\u{5B4}"] {
            #expect(ShownText.line(text).unicodeScalars.elementsEqual(text.unicodeScalars), "\(text.debugDescription)")
        }
        #expect(ShownText.line("PDF\u{200C}s") == "PDF\\u{200C}s")
        #expect(ShownText.line("PDF\u{200D}\u{647}") == "PDF\\u{200D}\u{647}")
        #expect(ShownText.line("\u{200C}\u{647}") == "\\u{200C}\u{647}")
        #expect(ShownText.line("a\u{200C}\u{200C}\u{647}") == "a\\u{200C}\\u{200C}\u{647}")
        // A second one in a row is hidden text, whatever came before.
        #expect(ShownText.line("\u{645}\u{200C}\u{200D}") == "\u{645}\u{200C}\\u{200D}")
        #expect(ShownText.line("\u{2764}\u{FE0F}\u{FE0F}") == "\u{2764}\u{FE0F}\\u{FE0F}")
        #expect(ShownText.line("1\u{FE0F}") == "1\\u{FE0F}")
        #expect(ShownText.line("\u{201C}\u{200D}") == "\u{201C}\\u{200D}")
    }

    private func shortcutFile(_ code: Int, _ name: String, modifiers: UInt64 = 0) throws -> Data {
        try Fixture.file(settings: ["shortcut.dictation": ["keyCode": code, "modifiers": modifiers, "keyName": name]])
    }

    @Test func anImportedShortcutIsNamedFromItsKeyCodeOnThisLayout() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        var saved: [DictationShortcut?] = []
        fixture.model.applyImportedShortcut = {
            saved.append($0)
            ShortcutSettings.save($0, in: fixture.defaults)
            return nil
        }
        // Key 12 is Q on a US keyboard, and the file calls it W.
        let file = try shortcutFile(12, "W")
        fixture.preview(file)
        #expect(fixture.model.transfer.plan?.changes.map(\.new) == ["Q (key code 12)"])
        fixture.model.transfer.confirmImport()
        #expect(saved == [DictationShortcut(keyCode: 12, keyName: "Q")])
        // The same file, and one with any other name for the same keys, has nothing left to change.
        for again in [file, try shortcutFile(12, "Q"), try shortcutFile(12, "Key 12")] {
            fixture.preview(again)
            #expect(fixture.model.transfer.plan?.changes == [])
            #expect(fixture.model.transfer.plan?.skipped == [])
        }
        // A saved name from another layout stays through a file for the same keys.
        fixture.model.keyCharacters = { _, _ in "a" }
        fixture.preview(try SettingsTransferEngine.export(from: fixture.model))
        #expect(fixture.model.transfer.plan?.isEmpty == true)
    }

    @Test func aKeyTheLayoutCannotNameIsCalledByItsNumber() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        fixture.model.keyCharacters = { code, _ in code == 13 ? "\u{F700}" : nil }
        for (code, name) in [(12, "Key 12"), (13, "Key 13")] {
            fixture.preview(try shortcutFile(code, "W"))
            #expect(fixture.model.transfer.plan?.changes.map(\.new) == ["\(name) (key code \(code))"])
        }
        // A key with a name of its own on every layout needs no key code.
        fixture.preview(try shortcutFile(96, "F5"))
        #expect(fixture.model.transfer.plan?.changes.map(\.new) == ["F5"])
    }

    @Test func theNameAsksForTheShiftedCharacterOnlyWithShift() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        fixture.model.keyCharacters = { _, shifted in shifted ? "!" : "1" }
        fixture.preview(try shortcutFile(18, "1", modifiers: controlOption))
        #expect(fixture.model.transfer.plan?.changes.map(\.new) == ["\u{2303}\u{2325}1"])
        fixture.preview(try shortcutFile(18, "!", modifiers: CGEventFlags.maskShift.rawValue))
        #expect(fixture.model.transfer.plan?.changes.map(\.new) == ["\u{21E7}!"])
    }

    @Test func aSkippedShortcutIsNamedFromItsKeyCodeToo() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        fixture.model.setToneShortcut(.controlOption, for: .formal)
        fixture.preview(try shortcutFile(3, "J", modifiers: controlOption))
        #expect(
            fixture.model.transfer.plan?.skipped.map(\.reason) == ["\u{2303}\u{2325}F clashes with the Formal tone shortcut."])
    }

    @Test func theCurrentLayoutNamesALetterKey() {
        #expect(SystemPasteKeyResolver.characters(for: 0, shifted: false)?.isEmpty == false)
    }

    @Test(arguments: ["", "  \n"])
    func aContextAppWithNoNameIsRefused(_ name: String) throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        fixture.preview(
            try Fixture.file(settings: ["style.contexts": ["work": ["removed": [], "apps": [["bundleID": "test.chat", "appName": name]], "sites": []]]]))
        let plan = try #require(fixture.model.transfer.plan)
        #expect(plan.changes == [])
        #expect(plan.skipped == [.init(label: "Style contexts", reason: "The value in the file isn't valid.")])
    }

    @Test func thePreviewEscapesFileTextAndTheImportKeepsIt() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let appName = "Note\u{202E}pad\nTwo"
        let instructions = "Be brief.\u{E0041} Skipped"
        let written = "first\nsecond"
        fixture.preview(
            try Fixture.file(
                settings: [
                    "cleanup.instructions": instructions,
                    "style.appRules": ["apps": [["bundleID": "test.editor", "appName": appName, "level": "off"]], "websites": []],
                ],
                dictionary: [["heard": "two lines", "written": written]]))
        let plan = try #require(fixture.model.transfer.plan)
        let details = plan.changes.flatMap(\.details)
        #expect(details.contains { $0.hasPrefix("Add app Note\\u{202E}pad\u{23CE}Two (test.editor)") })
        #expect(plan.spellings.map(\.written) == [written])

        fixture.model.transfer.confirmImport()

        #expect(fixture.model.transfer.result?.notApplied.isEmpty == true)
        #expect(fixture.model.cleanup.instructions == instructions)
        #expect(try AppCleanupStyles.load(fixture.defaults).entries.map(\.appName) == [appName])
        #expect(try #require(fixture.model.spellings).store.allRules().map(\.written) == [written])
    }

    @Test func listsAndTextAreShownInFull() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        fixture.model.addSendAfterInsert(bundleID: "test.old")
        fixture.model.setInstructions("Old words.")
        let ids = (1...9).map { "test.app\($0)" }
        let long = String(repeating: "Keep every word of this. ", count: 18) + "Last."
        fixture.preview(
            try Fixture.file(settings: [
                "send.apps": ids, "delivery.typedApps": ids, "delivery.formattedApps": ids,
                "delivery.splitPasteTerminals": ["com.mitchellh.ghostty"],
                "cleanup.instructions": long, "send.byVoicePhrases": ["send it", "and go"], "text.roleFonts": ["body": "Menlo"],
            ]))
        let plan = try #require(fixture.model.transfer.plan)
        let details = Dictionary(uniqueKeysWithValues: plan.changes.map { ($0.name, $0.details) })
        #expect(details["send.apps"] == ids.map { "Add \($0)" } + ["Remove test.old"])
        #expect(details["delivery.typedApps"] == ids.map { "Add \($0)" })
        #expect(details["delivery.formattedApps"] == ids.map { "Add \($0)" })
        #expect(details["delivery.splitPasteTerminals"] == ["Add Ghostty"])
        #expect(details["cleanup.instructions"] == ["Now: Old words.", "New: \(long)"])
        #expect(details["send.byVoicePhrases"] == ["Add \u{201C}and go\u{201D}", "Remove \u{201C}send message\u{201D}"])
        #expect(details["text.roleFonts"] == ["Body: Base font \u{2192} Menlo"])
    }

    // MARK: Imports reach the running app

    /// How to tell, from what the app holds or was told, that a setting arrived. A new setting needs a row here.
    private var reaches: [String: (SettingsModel, SettingsModel) -> Bool] {
        var rows: [String: (SettingsModel, SettingsModel) -> Bool] = [
            "shortcut.voiceEdit": { $0.voiceEditShortcut == $1.voiceEditShortcut },
            "shortcut.translate": { $0.translateShortcut == $1.translateShortcut },
            "input.recordingMode": { $0.recordingMode == $1.recordingMode },
            "input.mouseButton": { $0.mouseTrigger == $1.mouseTrigger },
            "language.dictation": { $0.dictationLanguage == $1.dictationLanguage },
            "language.autoDetect": { $0.autoDetectLanguages == $1.autoDetectLanguages },
            "language.matchKeyboard": { $0.matchKeyboardLanguage == $1.matchKeyboardLanguage },
            "cleanup.level": { $0.cleanup.level == $1.cleanup.level },
            "cleanup.removeFillers": { $0.cleanup.fillers == $1.cleanup.fillers },
            "cleanup.spokenCommands": { $0.cleanup.spokenCommands == $1.cleanup.spokenCommands },
            "cleanup.slashCommands": { $0.cleanup.slashCommands == $1.cleanup.slashCommands },
            "cleanup.spokenEmoji": { $0.cleanup.spokenEmoji == $1.cleanup.spokenEmoji },
            "cleanup.formatNumbers": { $0.cleanup.numbers == $1.cleanup.numbers },
            "cleanup.defaultTone": { $0.cleanup.style == $1.cleanup.style },
            "cleanup.instructions": { $0.cleanup.instructions == $1.cleanup.instructions },
            "style.appRules": { $0.appStyles.entries == $1.appStyles.entries && $0.appStyles.websites == $1.appStyles.websites },
            "style.contexts": { $0.appStyles.contexts == $1.appStyles.contexts },
            "style.spokenTone": { $0.spokenToneEnabled == $1.spokenToneEnabled },
            "translation.target": { $0.translateTarget == $1.translateTarget },
            "send.shortcut": { $0.sendChord == $1.sendChord },
            "send.apps": { $0.sendAfterInsertBundleIDs == $1.sendAfterInsertBundleIDs },
            "send.byVoicePhrases": { $0.spokenSendPhrases == $1.spokenSendPhrases },
            "send.byVoice": { $0.spokenSendEnabled == $1.spokenSendEnabled },
            "delivery.typedApps": { $0.typedDeliveryBundleIDs == $1.typedDeliveryBundleIDs },
            "delivery.formattedApps": { $0.formattedPasteBundleIDs == $1.formattedPasteBundleIDs },
            "delivery.splitPasteTerminals": { $0.chunkedTerminals == $1.chunkedTerminals },
            "recording.sounds": { $0.sounds == $1.sounds },
            "recording.liveWords": { $0.livePreview == $1.livePreview },
            "recording.quietOtherAudio": { $0.quietAudioMode == $1.quietAudioMode },
            "recording.keepBluetoothMicReady": { $0.microphone.ready == $1.microphone.ready },
            "recognition.boostSavedWords": { $0.boostSavedWords == $1.boostSavedWords },
            "recognition.learnFromCorrections": { $0.learnCorrections == $1.learnCorrections },
            "recognition.namesOnScreen": { $0.contextNames == $1.contextNames },
            "recognition.editorCodeNames": { $0.editorHints == $1.editorHints },
            "pill.style": { $0.skin == $1.skin },
            "pill.size": { $0.pillSize == $1.pillSize },
            "pill.position": { $0.pillPosition == $1.pillPosition },
            "pill.readoutColour": { $0.readoutColour == $1.readoutColour },
            "text.font": { $0.font == $1.font },
            "text.overrideFonts": { $0.fontOverrides.enabled == $1.fontOverrides.enabled },
            "text.roleFonts": { $0.fontOverrides.families == $1.fontOverrides.families },
            "app.showInDock": { $0.dockIconMode == $1.dockIconMode },
            "app.easyReader": { $0.easyReader == $1.easyReader },
            "trophies.achievements": { $0.stats.achievements.isEnabled == $1.stats.achievements.isEnabled },
        ]
        for tone in ToneShortcut.tones {
            rows["shortcut.tone.\(tone.rawValue)"] = { $0.toneShortcuts[tone] == $1.toneShortcuts[tone] }
        }
        return rows
    }

    @Test func everyImportedSettingReachesTheRunningApp() throws {
        let source = try Fixture()
        defer { source.tearDown() }
        let target = try Fixture()
        defer { target.tearDown() }
        let clean = try Fixture()
        defer { clean.tearDown() }
        source.changeEverything()
        var shortcuts: [DictationShortcut?] = []
        var speakers: [Bool] = []
        target.model.applyImportedShortcut = {
            shortcuts.append($0)
            return nil
        }
        target.model.applyImportedSpeakers = {
            speakers.append($0)
            return nil
        }
        var fontPosts = 0
        let observer = NotificationCenter.default.addObserver(forName: Typography.didChange, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { fontPosts += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        target.preview(try SettingsTransferEngine.export(from: source.model))
        target.model.transfer.confirmImport()
        #expect(target.model.transfer.result?.notApplied == [])

        // These two have no state on the model; the app is told directly.
        let toldOnly: Set = ["shortcut.dictation", "files.identifySpeakers"]
        let reaches = reaches
        #expect(Set(reaches.keys).union(toldOnly) == Set(PortableSettings.all.map(\.name)))
        for (name, same) in reaches {
            #expect(!same(clean.model, source.model), "\(name) wasn't changed from its default")
            #expect(same(target.model, source.model), "\(name) didn't reach the model")
        }
        #expect(shortcuts == [DictationShortcut(keyCode: 96, modifiers: 0, keyName: "F5")])
        #expect(speakers == [true])

        let calls = target.calls
        #expect(calls.cleanup == 8, "the default tone updates cleanup once")
        #expect(calls.skins == Array(repeating: source.model.skin, count: 4), "style, size, position and colour each redraw the pill")
        #expect(calls.recordingModes == [.toggle])
        #expect(calls.mouseTriggers == [.middle])
        #expect(calls.languages == [source.model.dictationLanguage, source.model.dictationLanguage])
        #expect(calls.micReady == 1)
        #expect(calls.quietAudio == [source.model.quietAudioMode])
        #expect(calls.boost == [source.model.boostSavedWords])
        #expect(calls.dock == [source.model.dockIconMode])
        #expect(calls.voiceEdit == [.controlOptionE])
        #expect(calls.toneShortcuts == 3)
        #expect(calls.translate == 2, "the translate shortcut and its language")
        #expect(fontPosts >= 5, "the font, the override switch and each of the three parts")
    }

    // MARK: Shortcut names

    @Test func aShortcutNameThatIsntTheKeysIsRefused() throws {
        let setting = try #require(PortableSettings.named("shortcut.dictation"))
        func accepted(_ code: Int, _ name: String) -> Bool {
            setting.validate(.object(["keyCode": .int(code), "modifiers": .int(0), "keyName": .string(name)])) != nil
        }
        #expect(accepted(96, "F5"))
        #expect(accepted(36, "Return"))
        #expect(!accepted(96, "F6"))
        #expect(!accepted(36, "Space"))
        #expect(!accepted(12, "Return"))
        #expect(!accepted(12, "return"))
        #expect(!accepted(12, "F5 "))
        #expect(!accepted(12, "Right  Command"))
        #expect(!accepted(12, "Key 13"))
        #expect(!accepted(12, "\u{2318}Q"))
        #expect(!accepted(12, "Fn+Q"))
        #expect(!accepted(12, "Command Q"))
        #expect(accepted(12, "Q"))
        #expect(accepted(12, "Key 12"))
    }

    @Test func whatTheRecorderSavesStillRoundTrips() throws {
        let setting = try #require(PortableSettings.named("shortcut.dictation"))
        let typed: [String?] = [
            nil, "", "a", "z", "1", "+", "<", "`", "\u{00E9}", "\u{00E4}", "\u{00DF}", "\u{00FC}", "\u{00F1}", "\u{00F8}", "\u{00A7}", "\u{0451}", "\u{0636}",
            "\u{3042}", " ", "\t", "\u{F700}",
        ]
        var recorded = 0
        for code in UInt16(0)..<128 where code != 63 {
            for characters in typed {
                let name = ShortcutKeyNames.name(for: code, characters: characters)
                let shortcut = DictationShortcut(keyCode: code, modifiers: 0, keyName: name)
                guard shortcut.isValid else { continue }
                recorded += 1
                let value = try #require(SettingsValue.encoding(shortcut))
                #expect(setting.validate(value) == value, "\(code) named \(name)")
            }
        }
        #expect(recorded > 2_000)

        // Through the recorder itself, on a German layout: the key at US Y types Z.
        let recorder = ShortcutRecorder(saved: nil)
        recorder.begin()
        recorder.receive(TapSample(kind: .keyDown, keyCode: 16, flags: 0, timestamp: 0, isAutorepeat: false), keyName: "z")
        recorder.receive(TapSample(kind: .keyUp, keyCode: 16, flags: 0, timestamp: 0, isAutorepeat: false))
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        #expect(recorder.save { ShortcutSettings.apply($0, in: fixture.defaults) { _ in nil } })
        #expect(ShortcutSettings.load(fixture.defaults)?.keyName == "Z")
        let target = try Fixture()
        defer { target.tearDown() }
        target.model.keyCharacters = { code, _ in code == 16 ? "z" : nil }
        target.preview(try SettingsTransferEngine.export(from: fixture.model))
        target.model.transfer.confirmImport()
        #expect(ShortcutSettings.load(target.defaults) == ShortcutSettings.load(fixture.defaults))
    }

    @Test func aRefusedDictationShortcutLeavesTheOtherShortcutsAlone() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        fixture.model.setToneShortcut(.controlOption, for: .formal)
        fixture.model.applyImportedShortcut = { _ in "The input listener could not start." }
        fixture.preview(
            try Fixture.file(settings: [
                "shortcut.dictation": formalCombo, "shortcut.tone.formal": "off", "shortcut.voiceEdit": "controlOptionE",
                "shortcut.translate": "controlOption", "app.easyReader": true,
            ]))
        #expect(fixture.model.transfer.plan?.changes.count == 5)
        fixture.model.transfer.confirmImport()
        let result = try #require(fixture.model.transfer.result)
        let left = "Left as it was, because the shortcut couldn't be changed."
        #expect(
            result.notApplied == [
                .init(label: "Shortcut", reason: "The input listener could not start."),
                .init(label: "Edit by voice shortcut", reason: left), .init(label: "Formal shortcut", reason: left),
                .init(label: "Translate shortcut", reason: left),
            ])
        #expect(result.settings == 1)
        #expect(fixture.model.easyReader)
        #expect(ToneShortcut.current(.formal, in: fixture.defaults) == .controlOption)
        #expect(VoiceEditShortcut.current(fixture.defaults) == .off)
        #expect(TranslateShortcut.current(fixture.defaults) == .off)
    }

    // MARK: Bundle identifiers and send by voice

    @Test func anExportWithAnUnderscoreInAnAppIdentifierImports() throws {
        let source = try Fixture()
        defer { source.tearDown() }
        source.model.addSendAfterInsert(bundleID: "test.my_sender")
        source.model.addTypedDelivery(bundleID: "test.my_typist")
        source.model.addFormattedPaste(bundleID: "test.my_writer")
        source.model.addContextApp(.work, bundleID: "test.my_chat", appName: "Chat")
        // The app rules refuse an underscore themselves, so no export can carry one.
        source.model.setAppStyle(bundleID: "test.my_rule", appName: "Rule", tone: .formal)
        #expect(source.model.appStylesError != nil)
        #expect(source.model.appStyles.entries.isEmpty)

        let target = try Fixture()
        defer { target.tearDown() }
        target.preview(try SettingsTransferEngine.export(from: source.model))
        #expect(target.model.transfer.plan?.skipped == [])
        target.model.transfer.confirmImport()
        #expect(target.model.sendAfterInsertBundleIDs == ["test.my_sender"])
        #expect(target.model.typedDeliveryBundleIDs == ["test.my_typist"])
        #expect(target.model.formattedPasteBundleIDs == ["test.my_writer"])
        #expect(target.model.appStyles.contexts.context(bundleID: "test.my_chat") == .work)

        target.preview(
            try Fixture.file(settings: [
                "send.apps": ["has space"], "delivery.typedApps": [""], "delivery.formattedApps": ["test.a", "test.a"],
                "style.contexts": ["work": ["removed": [String](), "apps": [["bundleID": "a\nb", "appName": "A"]], "sites": [String]()]],
                "style.appRules": ["apps": [["bundleID": "test.my_rule", "appName": "R", "level": "off"]], "websites": [Any]()],
            ]))
        #expect(target.model.transfer.plan?.changes == [])
        #expect(target.model.transfer.plan?.skipped.count == 5)
    }

    @Test func sendByVoiceTakesWhatTheSettingsBoxCanHold() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        for bad in [["a,b"], [" padded"], [""], ["two\nlines"]] as [[String]] {
            fixture.preview(try Fixture.file(settings: ["send.byVoicePhrases": bad]))
            #expect(fixture.model.transfer.plan?.skipped.map(\.label) == ["Phrases"], "\(bad)")
        }
        fixture.preview(try Fixture.file(settings: ["send.byVoicePhrases": [String](), "send.byVoice": "yes"]))
        #expect(fixture.model.transfer.plan?.skipped.map(\.label) == ["Say a phrase at the end to send"])
        fixture.preview(try Fixture.file(settings: ["send.byVoicePhrases": ["ok, "], "send.byVoice": true]))
        #expect(fixture.model.transfer.plan?.changes.map(\.name) == ["send.byVoice"])
        fixture.preview(try Fixture.file(settings: ["send.byVoicePhrases": ["go!", "over and out"], "send.byVoice": true]))
        fixture.model.transfer.confirmImport()
        #expect(fixture.model.spokenSendPhrases == ["go!", "over and out"])
        #expect(fixture.model.spokenSendEnabled)
    }

    // MARK: Unsaved instructions

    @Test func unsavedCleanupInstructionsBlockTheImport() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        FontRegistry.registerBundledFonts()
        let (view, window) = SettingsRender.host(
            StylePage(model: fixture.model, initialTab: .cleanup), dark: false, size: NSSize(width: 700, height: 900))
        func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }
        let box = try #require(descendants(of: view).compactMap { $0 as? NSTextView }.first)
        #expect(fixture.model.unsavedInstructions.isEmpty)
        fixture.preview(try Fixture.file(settings: ["app.easyReader": true]))

        box.insertText("Be brief.", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(await awaitCondition { !fixture.model.unsavedInstructions.isEmpty })
        fixture.model.transfer.confirmImport()
        #expect(fixture.model.transfer.blocked == "Save or discard the cleanup instructions you're editing first.")
        #expect(!fixture.model.easyReader)

        // The box going away keeps its text, so the import stays blocked until it is saved.
        window.contentView = nil
        window.contentView = NSView()
        fixture.model.transfer.confirmImport()
        #expect(!fixture.model.easyReader)
        fixture.model.setInstructions("Be brief.")
        fixture.model.keepInstructions("style-instructions-global", nil, saved: "Be brief.")
        // Spaces alone don't block it, and the import drops them.
        fixture.model.keepInstructions("style-instructions-global", "Be brief. ", saved: "Be brief.")
        fixture.model.transfer.confirmImport()
        #expect(fixture.model.easyReader)
        #expect(fixture.model.instructionDrafts.isEmpty)
    }

    // MARK: Key coverage

    /// Quoted text that the scan below matches but that isn't a defaults key.
    private static let notDefaultsKeys: Set<String> = ["", "--hotkey-log", "MOUTHTYPE_API_KEY", "mouthtype.OffPool.flag", "key:"]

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
