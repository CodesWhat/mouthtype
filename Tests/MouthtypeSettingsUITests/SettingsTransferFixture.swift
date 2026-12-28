import Foundation
import MouthtypeCore
import MouthtypeTestSupport
import ServiceManagement
import Testing

@testable import MouthtypeMac

private final class OffLoginService: LoginItemService {
    var status: SMAppService.Status { .notRegistered }
    func register() throws {}
    func unregister() throws {}
    func openSystemSettings() {}
}

/// What the model told the running app, in the order it did.
@MainActor final class AppCalls {
    var cleanup = 0
    var skins: [PillSkinKind] = []
    var recordingModes: [RecordingMode] = []
    var mouseTriggers: [MouseTrigger] = []
    var languages: [DictationLanguageSetting] = []
    var micReady = 0
    var quietAudio: [QuietAudioMode] = []
    var boost: [Bool] = []
    var dock: [DockIconMode] = []
    var voiceEdit: [VoiceEditShortcut] = []
    var toneShortcuts = 0
    var translate = 0
}

/// A settings model over its own defaults suite and a temp directory, so nothing reaches the real app's settings or files.
@MainActor final class SettingsTransferFixture {
    let suite: String
    let defaults: UserDefaults
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("settings-transfer-\(UUID().uuidString)", isDirectory: true)
    let dictionaryFolder: URL
    let phrasesFolder: URL
    let vocabulary: FileVocabulary
    let phraseStore: FilePhrases
    let model: SettingsModel
    let calls = AppCalls()

    /// The app keeps both libraries in one folder, so they share its lock.
    init(sharingFolder: Bool = false) throws {
        suite = TestDefaults.name("SettingsTransferTests")
        defaults = try #require(TestDefaults.suite(suite))
        dictionaryFolder = directory.appendingPathComponent("dictionary", isDirectory: true)
        phrasesFolder = sharingFolder ? dictionaryFolder : directory.appendingPathComponent("phrases", isDirectory: true)
        try FileManager.default.createDirectory(at: dictionaryFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: phrasesFolder, withIntermediateDirectories: true)
        vocabulary = FileVocabulary(url: dictionaryFolder.appendingPathComponent("dictionary.json"))
        phraseStore = FilePhrases(url: phrasesFolder.appendingPathComponent("phrases.json"))
        model = SettingsModel(
            defaults: defaults, loginItem: LoginItem(service: OffLoginService()),
            onCleanupChanged: { [calls] in calls.cleanup += 1 },
            onSkinChanged: { [calls] in calls.skins.append($0) },
            onRecordingModeChanged: { [calls] in
                calls.recordingModes.append($0)
                return InputChange()
            },
            onMouseTriggerChanged: { [calls] in
                calls.mouseTriggers.append($0)
                return InputChange()
            },
            onDictationLanguageChanged: { [calls] in calls.languages.append($0) },
            microphone: MicrophoneSettingsModel(
                defaults: defaults, devices: { [] }, defaultInput: { 0 }, onReadyChanged: { [calls] in calls.micReady += 1 }),
            onQuietOtherAudioChanged: { [calls] in calls.quietAudio.append($0) },
            onBoostSavedWordsChanged: { [calls] in calls.boost.append($0) },
            onDockIconModeChanged: { [calls] in calls.dock.append($0) },
            onVoiceEditShortcutChanged: { [calls] in calls.voiceEdit.append($0) },
            onToneShortcutChanged: { [calls] in calls.toneShortcuts += 1 },
            onTranslateShortcutChanged: { [calls] in calls.translate += 1 },
            stats: StatsModel(observing: false, defaults: defaults), spellings: SpellingEditor(store: vocabulary),
            phrases: PhraseEditor(store: phraseStore))
        model.keyCharacters = { code, _ in SettingsTransferFixture.usKeys[code] }
    }

    /// The keys these tests use, as a US layout types them, so no test depends on the Mac's own.
    static let usKeys: [UInt16: String] = [3: "f", 12: "q", 13: "w", 16: "y"]

    func tearDown() {
        for folder in [dictionaryFolder, phrasesFolder] { setWritable(true, folder) }
        try? FileManager.default.removeItem(at: directory)
    }

    /// A read-only folder still reads, and refuses the atomic write.
    func setWritable(_ writable: Bool, _ folder: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: writable ? 0o700 : 0o500], ofItemAtPath: folder.path)
    }

    var saved: [String: Any] { defaults.persistentDomain(forName: suite) ?? [:] }

    func values() -> [String: SettingsValue] {
        var values: [String: SettingsValue] = [:]
        for setting in PortableSettings.all { values[setting.name] = setting.read(defaults) }
        return values
    }

    func preview(_ data: Data) {
        model.transfer.previewImport(data: data, fileName: "settings.json")
    }

    static func file(settings: [String: Any] = [:], dictionary: [Any] = [], phrases: [Any] = []) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "format": "mouthtype.settings", "version": 1, "app": "0.0.0", "settings": settings, "dictionary": dictionary, "phrases": phrases,
        ])
    }

    /// Sets every portable setting away from its default through the setters the Settings window uses.
    func changeEverything() {
        ShortcutSettings.save(DictationShortcut(keyCode: 96, modifiers: 0, keyName: "F5"), in: defaults)
        model.setVoiceEditShortcut(.controlOptionE)
        model.setToneShortcut(.controlOption, for: .formal)
        model.setToneShortcut(.controlOptionCommand, for: .casual)
        model.setToneShortcut(.controlOption, for: .veryCasual)
        model.setTranslateShortcut(.controlOption)
        model.setRecordingMode(.toggle)
        model.setMouseTrigger(.middle)
        model.setDictationLanguage(DictationLanguageSetting(pickerValue: "fr") ?? .auto)
        model.setAutoDetectLanguages([.init(rawValue: "fr"), .init(rawValue: "de")].compactMap { $0 })
        model.setMatchKeyboardLanguage(!MatchKeyboardLanguageSetting.isEnabled(defaults))
        model.setLevel(CleanupSettings.load(defaults).level == .off ? .medium : .off)
        model.setFillers(!CleanupSettings.load(defaults).fillers)
        model.setSpokenCommands(!CleanupSettings.load(defaults).spokenCommands)
        model.setSlashCommands(!CleanupSettings.load(defaults).slashCommands)
        model.setSpokenEmoji(!CleanupSettings.load(defaults).spokenEmoji)
        model.setNumbers(!CleanupSettings.load(defaults).numbers)
        model.setTone(.excited)
        model.setLowercaseStarts(true)
        model.setDropFinalStop(true)
        model.setInstructions("Use British spelling.")
        model.updateAppStyles {
            try $0.set(bundleID: "test.editor", appName: "Editor", style: StylePreset.veryCasual.options, level: .light, instructions: "Short.")
            try $0.set(bundleID: "test.mail", appName: "Mailer", style: nil, level: .off)
            try $0.setWebsite(domain: "example.org", style: StylePreset.excited.options)
        }
        model.updateAppStyles {
            $0.contexts.setTone(.email, .casual)
            $0.contexts.setLevel(.other, .light)
            $0.contexts.addApp(.work, bundleID: "test.chat", appName: "Chat")
            $0.contexts.addSite(.personal, domain: "example.com")
        }
        model.setSpokenToneEnabled(!SpokenToneSettings(defaults: defaults).enabled)
        model.setTranslateTarget("es")
        model.setSendChord(.commandReturn)
        model.addSendAfterInsert(bundleID: "test.send")
        model.setSpokenSendPhrases("ship it, over and out")
        model.setSpokenSendEnabled(true)
        model.addTypedDelivery(bundleID: "test.typed")
        model.addFormattedPaste(bundleID: "test.formatted")
        model.setChunks(true, bundleID: "com.apple.Terminal")
        model.setSounds(!SoundPreference.isEnabled(defaults))
        model.setLivePreview(!LivePreviewPreference.isEnabled(defaults))
        model.setQuietAudioMode(QuietAudioPreference.mode(defaults) == .mute ? .lower : .mute)
        model.microphone.setReady(.oneMinute)
        model.setBoostSavedWords(!VocabularyBoostSetting.isEnabled(defaults))
        model.setLearnCorrections(!CorrectionSettings.isEnabled(defaults))
        model.setContextNames(!ContextNamesSetting.isEnabled(defaults))
        model.setEditorHints(!EditorHintsSetting.isEnabled(defaults))
        _ = model.applyImportedSpeakers(true)
        model.setSkin(PillSkinPreference.current(defaults) == .hifi ? .classic : .hifi)
        model.setPillSize(.large)
        model.setPillPosition(.top)
        model.setReadoutColour(.red)
        model.setFont(.custom("Helvetica"))
        model.setFontOverridesEnabled(true)
        model.setFontFamily("Menlo", for: .heading)
        model.setDockIconMode(DockIconMode.current(defaults) == .always ? .never : .always)
        model.setEasyReader(true)
        model.setAdvancedOptions(true)
        model.stats.setAchievementsEnabled(!AchievementStore(defaults: defaults).isEnabled)
        model.stats.achievements.setShelfHidden(true)
    }
}
