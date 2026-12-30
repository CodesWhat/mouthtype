import CoreGraphics
import Foundation
import MouthtypeCore

/// The settings file: `{"format": "mouthtype.settings", "version": 1, "app", "settings", "dictionary", "phrases"}`.
struct SettingsFile {
    static let format = "mouthtype.settings"
    static let version = 1
    static let maximumBytes = 5 * 1_048_576

    var settings: [String: SettingsValue] = [:]
    var dictionary: [SettingsValue] = []
    var phrases: [SettingsValue] = []

    struct Refusal: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    static func defaultName(on date: Date = Date(), timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "Mouthtype Settings %04d-%02d-%02d.json", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    static func parse(_ data: Data) throws -> SettingsFile {
        guard data.count <= maximumBytes else { throw Refusal(message: "Choose a settings file of 5 MiB or smaller.") }
        guard let root = try? JSONDecoder().decode(SettingsValue.self, from: data) else {
            throw Refusal(message: "This file isn't valid JSON.")
        }
        let wrongFormat = Refusal(message: "This isn't a Mouthtype settings file.")
        guard case .object(let fields) = root, fields["format"] == .string(format), case .int(let found) = fields["version"], found >= 1
        else { throw wrongFormat }
        guard found <= version else {
            throw Refusal(message: "This file was made by a newer version of Mouthtype. Update Mouthtype, then import it.")
        }
        var file = SettingsFile()
        switch fields["settings"] {
        case nil: break
        case .object(let settings): file.settings = settings
        default: throw wrongFormat
        }
        func rows(_ name: String, _ noun: String) throws -> [SettingsValue] {
            switch fields[name] {
            case nil: return []
            case .array(let rows):
                guard rows.count <= SpellingCSV.maximumRows else { throw Refusal(message: "This file has more than 5,000 \(noun).") }
                return rows
            default: throw wrongFormat
            }
        }
        file.dictionary = try rows("dictionary", "spellings")
        file.phrases = try rows("phrases", "phrases")
        return file
    }

    /// Pretty printed with sorted keys. Throws for a file that import would refuse.
    func encoded(app: String) throws -> Data {
        guard dictionary.count <= SpellingCSV.maximumRows, phrases.count <= SpellingCSV.maximumRows else {
            throw Refusal(message: "A settings file holds up to 5,000 spellings and 5,000 phrases. Delete some, then export again.")
        }
        let root = SettingsValue.object([
            "format": .string(Self.format), "version": .int(Self.version), "app": .string(app),
            "settings": .object(settings), "dictionary": .array(dictionary), "phrases": .array(phrases),
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(root)
        data.append(0x0A)
        guard data.count <= Self.maximumBytes else {
            throw Refusal(message: "Your settings, spellings and phrases come to more than 5 MiB, the most a settings file holds. Delete some spellings or phrases, then export again.")
        }
        return data
    }
}

/// What importing a file would do right now. Working it out changes nothing.
struct SettingsImportPlan: Equatable {
    struct Change: Equatable, Identifiable {
        let name: String
        let label: String
        let current: String
        let new: String
        /// What a list or set of rules gains, loses and changes. When there are any, they are shown instead of `current` and `new`.
        let details: [String]
        let currentValue: SettingsValue
        let value: SettingsValue
        var id: String { name }
    }

    /// Something in the file that won't be applied, and why.
    struct Note: Equatable {
        let label: String
        let reason: String
    }

    var changes: [Change] = []
    var spellings: [DictionaryRule] = []
    var phrases: [Snippet] = []
    var alreadySaved = 0
    /// Saved spellings and phrases that stay as they are though the file has something else for them.
    var kept: [Note] = []
    var skipped: [Note] = []
    var unknown = 0
    /// Why the dictionary or phrase library couldn't be read. Nothing is imported while this is set.
    var problem: String?
    /// The libraries as they were when this was worked out.
    var dictionaryContents: Data?
    var savedPhrases: [Snippet] = []

    var isEmpty: Bool { changes.isEmpty && spellings.isEmpty && phrases.isEmpty }
}

/// What an import did.
struct SettingsImportResult: Equatable {
    var settings = 0
    var spellings = 0
    var phrases = 0
    var notApplied: [SettingsImportPlan.Note] = []
}

@MainActor enum SettingsTransferEngine {
    /// A saved speed can be recovered from an older file but isn't carried by new exports or sync.
    private static let legacyTypingSpeed = PortableSetting.make(
        TypingBaselinePreference.key, "Saved typing speed", keys: [],
        read: { defaults -> Double?? in
            let speed = defaults.double(forKey: TypingBaselinePreference.key)
            return .some(TypingBaselinePreference.validWPM.contains(speed) ? speed : nil)
        },
        normalize: { speed in
            guard let speed, TypingBaselinePreference.validWPM.contains(speed) else { return nil }
            return .some(speed)
        },
        describe: { "\(($0 ?? StatsEngine.defaultTypingWPM).formatted(.number)) words per minute" },
        apply: { speed, model in
            model.defaults.set(speed, forKey: TypingBaselinePreference.key)
            model.stats.typingBaselineChanged()
            return nil
        })

    static func export(from model: SettingsModel, app: String = AppInfo.version) throws -> Data {
        var file = SettingsFile()
        for setting in PortableSettings.all {
            if let value = setting.read(model.defaults) { file.settings[setting.name] = value }
        }
        if let store = model.spellings?.store {
            file.dictionary = try store.allRules().map {
                .object(["heard": .string($0.heard), "written": .string($0.written), "starred": .bool($0.starred)])
            }
        }
        if let store = model.phrases?.store {
            file.phrases = try store.all().map { .object(["trigger": .string($0.trigger), "expansion": .string($0.expansion)]) }
        }
        return try file.encoded(app: app)
    }

    static func plan(_ file: SettingsFile, for model: SettingsModel) -> SettingsImportPlan {
        var plan = SettingsImportPlan()
        planSettings(file.settings, defaults: model.defaults, keyCharacters: model.keyCharacters, into: &plan)
        do {
            try planSpellings(file.dictionary, store: model.spellings?.store, into: &plan)
            try planPhrases(file.phrases, store: model.phrases?.store, into: &plan)
        } catch {
            plan.problem = error.localizedDescription
        }
        return plan
    }

    /// Saves the new spellings and phrases, then applies the settings. A library that can't be saved throws, and then
    /// nothing has changed.
    static func apply(_ plan: SettingsImportPlan, to model: SettingsModel) throws -> SettingsImportResult {
        if let problem = plan.problem { throw SettingsFile.Refusal(message: problem) }
        try saveLibraries(plan, model: model)
        // A box's leftover spaces must not cover what the file brings.
        model.dropUnchangedDrafts()
        var result = SettingsImportResult(spellings: plan.spellings.count, phrases: plan.phrases.count)
        // The setters compare with what the model holds, so it has to match what is saved.
        model.refresh()
        // The dictation shortcut is first. The other shortcuts were checked against its new value, so they need it.
        var shortcutRefused = false
        for change in plan.changes {
            let setting = change.name == legacyTypingSpeed.name ? legacyTypingSpeed : PortableSettings.named(change.name)
            guard let setting else { continue }
            if shortcutRefused, change.name.hasPrefix("shortcut.") {
                result.notApplied.append(.init(label: change.label, reason: "Left as it was, because the shortcut couldn't be changed."))
            } else if let reason = setting.apply(change.value, model) {
                result.notApplied.append(.init(label: change.label, reason: reason))
                if change.name == PortableSettings.dictationShortcutName { shortcutRefused = true }
            } else {
                result.settings += 1
            }
        }
        if !plan.spellings.isEmpty {
            model.spellings?.reload()
            model.spellings?.onLibraryChanged()
        }
        if !plan.phrases.isEmpty { model.phrases?.reload() }
        return result
    }

    private static func saveLibraries(_ plan: SettingsImportPlan, model: SettingsModel) throws {
        guard !plan.spellings.isEmpty || !plan.phrases.isEmpty,
            let folder = (model.spellings?.store.url ?? model.phrases?.store.url)?.deletingLastPathComponent()
        else { return }
        // Both libraries are in this folder. One lock covers the pair, so the rollback can't undo another writer's change.
        try LibraryLock.saving(in: folder) { try saveLocked(plan, model: model) }
    }

    private static func saveLocked(_ plan: SettingsImportPlan, model: SettingsModel) throws {
        let vocabulary = model.spellings?.store
        if !plan.spellings.isEmpty, let vocabulary {
            let rows = plan.spellings.enumerated().map { SpellingImportPreview.Row(id: $0.offset + 1, rule: $0.element, status: .add) }
            try vocabulary.importSpellingsHoldingLock(SpellingImportPreview(rows: rows, problem: nil, originalContents: plan.dictionaryContents))
        }
        guard !plan.phrases.isEmpty, let store = model.phrases?.store else { return }
        do {
            try store.importPhrasesHoldingLock(plan.phrases, expecting: plan.savedPhrases)
        } catch {
            // The spellings went in first; take them out again so a failed import leaves nothing behind.
            if !plan.spellings.isEmpty, let vocabulary {
                do { try vocabulary.restoreHoldingLock(contents: plan.dictionaryContents) } catch {
                    throw SettingsFile.Refusal(message: "The phrases couldn't be saved, but the new spellings were. Delete them on the Dictionary page if you don't want them.")
                }
            }
            throw error
        }
    }

    private static func planSettings(
        _ settings: [String: SettingsValue], defaults: UserDefaults, keyCharacters: (UInt16, Bool) -> String?, into plan: inout SettingsImportPlan
    ) {
        var incoming = settings
        incoming.removeValue(forKey: "app.advancedOptions")
        if incoming.removeValue(forKey: "trophies.hideShelf") == .bool(true) {
            incoming["trophies.achievements"] = .bool(false)
        }
        for name in incoming.keys where name != legacyTypingSpeed.name && PortableSettings.named(name) == nil { plan.unknown += 1 }
        for setting in PortableSettings.all + [legacyTypingSpeed] {
            guard let given = incoming[setting.name] else { continue }
            guard var value = setting.validate(given) else {
                plan.skipped.append(.init(label: setting.label, reason: "The value in the file isn't valid."))
                continue
            }
            guard let current = setting.read(defaults) else {
                plan.skipped.append(.init(label: setting.label, reason: "The saved value couldn't be read, so it's left alone."))
                continue
            }
            // The dictation shortcut is the one setting whose file value names a key. The name comes from the key code on
            // this Mac's layout instead, and the same keys as the saved shortcut are no change whatever either calls them.
            var codeNote = ""
            if setting.name == PortableSettings.dictationShortcutName, var shortcut = value.decoded(as: DictationShortcut.self) {
                if let saved = current.decoded(as: DictationShortcut.self),
                    saved.keyCode == shortcut.keyCode, saved.modifiers == shortcut.modifiers
                {
                    continue
                }
                let inFile = shortcut.keyName
                let shifted = shortcut.modifiers & CGEventFlags.maskShift.rawValue != 0
                shortcut.keyName = ShortcutKeyNames.name(for: shortcut.keyCode, characters: keyCharacters(shortcut.keyCode, shifted))
                if shortcut.keyName != inFile { codeNote = " (key code \(shortcut.keyCode))" }
                value = SettingsValue.encoding(shortcut) ?? value
            }
            guard value != current else { continue }
            let details = setting.differences(current, value)
            var was = setting.describe(current)
            var new = setting.describe(value)
            // Two values that read the same are shown as they are written in the file.
            if details.isEmpty, new == was { (was, new) = (current.json, value.json) }
            new += codeNote
            plan.changes.append(
                .init(name: setting.name, label: setting.label, current: was, new: new, details: details, currentValue: current, value: value))
        }
        dropClashingShortcuts(defaults: defaults, plan: &plan)
    }

    /// Takes out the shortcut changes that would land on a combination another shortcut holds. The dictation shortcut
    /// wins over the others in the same file, and a shortcut that isn't changing wins over one that is.
    private static func dropClashingShortcuts(defaults: UserDefaults, plan: inout SettingsImportPlan) {
        struct Preset {
            let name: String
            let holder: String
            let display: (String) -> String
            let combo: (String) -> GlobalShortcuts.Shortcut?
            let current: String
            let incoming: String?
            /// Tone and translate shortcuts are refused when they start with a modifier-only dictation shortcut.
            let checksPrefix: Bool
        }
        func incoming(_ name: String) -> String? {
            plan.changes.first { $0.name == name }?.value.decoded(as: String.self)
        }
        var presets = [
            Preset(
                name: PortableSettings.voiceEditShortcutName, holder: "Edit by voice",
                display: { VoiceEditShortcut(rawValue: $0)?.displayName ?? $0 },
                combo: { VoiceEditShortcut(rawValue: $0)?.shortcut }, current: VoiceEditShortcut.current(defaults).rawValue,
                incoming: incoming(PortableSettings.voiceEditShortcutName), checksPrefix: false)
        ]
        for tone in ToneShortcut.tones {
            presets.append(
                Preset(
                    name: PortableSettings.toneShortcutName(tone), holder: "the \(tone.title) tone shortcut",
                    display: { ToneShortcut.Choice(rawValue: $0).map { ToneShortcut.displayName($0, tone: tone) } ?? $0 },
                    combo: { ToneShortcut.Choice(rawValue: $0).flatMap { ToneShortcut.shortcut($0, tone: tone) } },
                    current: ToneShortcut.current(tone, in: defaults).rawValue,
                    incoming: incoming(PortableSettings.toneShortcutName(tone)), checksPrefix: true))
        }
        presets.append(
            Preset(
                name: PortableSettings.translateShortcutName, holder: "the translate shortcut",
                display: { TranslateShortcut.Choice(rawValue: $0).map(TranslateShortcut.displayName) ?? $0 },
                combo: { TranslateShortcut.Choice(rawValue: $0).flatMap(TranslateShortcut.shortcut) },
                current: TranslateShortcut.current(defaults).rawValue,
                incoming: incoming(PortableSettings.translateShortcutName), checksPrefix: true))

        let saved = ShortcutSettings.load(defaults)
        var newDictation: DictationShortcut?
        var changesDictation = false
        if let change = plan.changes.first(where: { $0.name == PortableSettings.dictationShortcutName }),
            let decoded = change.value.decoded(as: DictationShortcut?.self)
        {
            newDictation = decoded
            changesDictation = true
        }

        func conflict(_ preset: Preset, _ choice: String, dictation: DictationShortcut?, others: [(String, GlobalShortcuts.Shortcut)]) -> String? {
            guard let combo = preset.combo(choice) else { return nil }
            var holders: [(name: String, shortcut: GlobalShortcuts.Shortcut)] = [("Paste Last Take", .pasteLast), ("Copy Last Take", .copyLast)]
            if let dictation, !dictation.isModifier, let held = ToneShortcut.carbon(dictation) { holders.append(("the dictation shortcut", held)) }
            holders += others.map { (name: $0.0, shortcut: $0.1) }
            return ToneShortcut.conflict(
                combo, named: preset.display(choice), dictationShortcut: preset.checksPrefix ? dictation : nil, holders: holders)
        }

        var refused: [String: String] = [:]
        if changesDictation {
            refused[PortableSettings.dictationShortcutName] =
                presets.filter { $0.incoming == nil }.lazy
                .compactMap { preset -> String? in
                    guard conflict(preset, preset.current, dictation: newDictation, others: []) != nil else { return nil }
                    return "\(newDictation?.displayName ?? "Fn") clashes with \(preset.holder)."
                }.first
        }
        while true {
            let dictation = changesDictation && refused[PortableSettings.dictationShortcutName] == nil ? newDictation : saved
            var choices = Dictionary(uniqueKeysWithValues: presets.map { ($0.name, $0.incoming == nil ? $0.current : "off") })
            var presetRefused: [String: String] = [:]
            for preset in presets {
                guard let choice = preset.incoming else { continue }
                let others = presets.filter { $0.name != preset.name }.compactMap { other in
                    other.combo(choices[other.name] ?? "off").map { (other.holder, $0) }
                }
                if let reason = conflict(preset, choice, dictation: dictation, others: others) {
                    presetRefused[preset.name] = reason
                    choices[preset.name] = preset.current
                } else {
                    choices[preset.name] = choice
                }
            }
            // A shortcut kept because its new value was refused can still sit on the new dictation shortcut.
            let blocker = presets.first {
                presetRefused[$0.name] != nil && conflict($0, $0.current, dictation: newDictation, others: []) != nil
            }
            if changesDictation, refused[PortableSettings.dictationShortcutName] == nil, let blocker {
                refused[PortableSettings.dictationShortcutName] = "\(newDictation?.displayName ?? "Fn") clashes with \(blocker.holder)."
                continue
            }
            refused.merge(presetRefused) { first, _ in first }
            break
        }

        for change in plan.changes {
            if let reason = refused[change.name] { plan.skipped.append(.init(label: change.label, reason: reason)) }
        }
        plan.changes.removeAll { refused[$0.name] != nil }
    }

    private static func planSpellings(_ rows: [SettingsValue], store: FileVocabulary?, into plan: inout SettingsImportPlan) throws {
        guard !rows.isEmpty else { return }
        guard let store else { throw SettingsFile.Refusal(message: "The dictionary isn't available.") }
        plan.dictionaryContents = try store.contents()
        var saved: [String: String] = [:]
        for rule in try store.allRules() { saved[FileVocabulary.heardKey(rule.heard)] = rule.written }
        var seen: [String: String] = [:]
        struct Row: Decodable {
            let heard: String
            let written: String
            let starred: Bool?
        }
        for (index, value) in rows.enumerated() {
            guard let row = value.decoded(as: Row.self) else {
                plan.skipped.append(.init(label: "Spelling \(index + 1)", reason: "Expected a heard phrase and a spelling."))
                continue
            }
            let heard = row.heard.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let written = row.written.trimmingCharacters(in: .whitespacesAndNewlines)
            if let message = FileVocabulary.validationMessage(heard: heard, written: written) {
                plan.skipped.append(.init(label: "Spelling \(index + 1)", reason: message))
                continue
            }
            let key = FileVocabulary.heardKey(heard)
            if let existing = saved[key] {
                if existing == written {
                    plan.alreadySaved += 1
                } else {
                    plan.kept.append(.init(label: heard, reason: "Stays \u{201C}\(existing)\u{201D}."))
                }
            } else if let earlier = seen[key] {
                if earlier == written {
                    plan.alreadySaved += 1
                } else {
                    plan.skipped.append(.init(label: "Spelling \(index + 1)", reason: "Conflicts with another spelling in the file."))
                }
            } else {
                seen[key] = written
                plan.spellings.append(DictionaryRule(heard: heard, written: written, starred: row.starred ?? false))
            }
        }
    }

    private static func planPhrases(_ rows: [SettingsValue], store: FilePhrases?, into plan: inout SettingsImportPlan) throws {
        guard !rows.isEmpty else { return }
        guard let store else { throw SettingsFile.Refusal(message: "The phrase library isn't available.") }
        plan.savedPhrases = try store.all()
        var saved: [String: String] = [:]
        for phrase in plan.savedPhrases { saved[FilePhrases.triggerKey(phrase.trigger)] = phrase.expansion }
        var seen: [String: String] = [:]
        for (index, value) in rows.enumerated() {
            let row = "Phrase \(index + 1)"
            guard let given = value.decoded(as: Snippet.self) else {
                plan.skipped.append(.init(label: row, reason: "Expected a phrase and the text to insert."))
                continue
            }
            let phrase: Snippet
            do { phrase = try FilePhrases.validate([given])[0] } catch {
                plan.skipped.append(.init(label: row, reason: error.localizedDescription))
                continue
            }
            let key = FilePhrases.triggerKey(phrase.trigger)
            if let existing = saved[key] {
                if existing == phrase.expansion {
                    plan.alreadySaved += 1
                } else {
                    plan.kept.append(.init(label: phrase.trigger, reason: "Keeps its saved text."))
                }
            } else if let earlier = seen[key] {
                if earlier == phrase.expansion {
                    plan.alreadySaved += 1
                } else {
                    plan.skipped.append(.init(label: row, reason: "Conflicts with another phrase in the file."))
                }
            } else {
                seen[key] = phrase.expansion
                plan.phrases.append(phrase)
            }
        }
    }
}
