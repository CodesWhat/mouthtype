import Foundation
import MouthtypeCore

/// One setting a settings file can carry.
@MainActor struct PortableSetting {
    /// The setting's name in the file. It is part of the file format, so it doesn't follow the defaults key.
    let name: String
    /// What the Settings window calls it.
    let label: String
    /// The defaults keys behind it.
    let keys: [String]
    /// The saved value, or nil when what's saved can't be read.
    let read: (UserDefaults) -> SettingsValue?
    /// A file's value in the form `read` gives, or nil when its type or range is wrong. Nothing is coerced.
    let validate: (SettingsValue) -> SettingsValue?
    /// A validated value in words, for the import preview. Nothing is shortened.
    let describe: (SettingsValue) -> String
    /// For a list or a set of rules, what going from the first value to the second adds, removes and changes, a line
    /// each. Empty for a single value.
    let differences: (SettingsValue, SettingsValue) -> [String]
    /// Applies a validated value through the setter the Settings window uses. Returns why it wasn't applied, or nil.
    let apply: (SettingsValue, SettingsModel) -> String?

    /// `normalize` gives the value as it would be saved, or nil when it isn't allowed.
    static func make<T: Codable>(
        _ name: String, _ label: String, keys: [String], read: @escaping (UserDefaults) -> T?,
        normalize: @escaping (T) -> T?, describe: @escaping (T) -> String,
        differences: ((T, T) -> [String])? = nil,
        apply: @escaping (T, SettingsModel) -> String?
    ) -> PortableSetting {
        PortableSetting(
            name: name, label: label, keys: keys,
            read: { read($0).flatMap { SettingsValue.encoding($0) } },
            validate: { $0.decoded(as: T.self).flatMap(normalize).flatMap { SettingsValue.encoding($0) } },
            describe: { $0.decoded(as: T.self).map(describe) ?? "" },
            differences: { old, new in
                guard let differences, let old = old.decoded(as: T.self), let new = new.decoded(as: T.self) else { return [] }
                return differences(old, new)
            },
            apply: { value, model in
                guard let typed = value.decoded(as: T.self) else { return "The value couldn't be read." }
                return apply(typed, model)
            })
    }
}

/// The settings a settings file can carry, and every saved key that stays on this Mac. A test walks the keys the app
/// declares and fails when one is in neither list, so a new setting gets a decision.
@MainActor enum PortableSettings {
    static let dictationShortcutName = "shortcut.dictation"
    static let voiceEditShortcutName = "shortcut.voiceEdit"
    static let translateShortcutName = "shortcut.translate"
    static func toneShortcutName(_ tone: StylePreset) -> String { "shortcut.tone.\(tone.rawValue)" }

    /// Never exported or imported.
    static var excluded: [String: String] {
        var keys: [String: String] = [
            AutomationRouter.enabledKey: "A file must not open the app to other programs.",
            DictationHook.pathKey: "A file must not choose a program for the app to run.",
            DictationHook.includeTextKey: "A file must not send your words to a script.",
            AudioRetentionPreference.ageKey: "Importing it could delete saved audio.",
            AudioRetentionPreference.sizeKey: "Importing it could delete saved audio.",
            TextRetentionPreference.key: "Importing it could delete saved history.",
            HistoryPauseSetting.key: "Importing it could stop history being saved.",
            FnRemapCoordinator.preferenceKey: "Changes the keyboard system-wide.",
            TriggerKeyPreference.key: "A file must not arm a recording key.",
            FnRemap.markerKey: "State of the system-wide keyboard remap.",
            FnRemap.originalKey: "State of the system-wide keyboard remap.",
            FnRemap.originalWasUnsetKey: "State of the system-wide keyboard remap.",
            PreferredMicrophone.defaultsKey: "This Mac's hardware.",
            MicrophonePriority.defaultsKey: "This Mac's hardware.",
            DefaultsQuietMuteMarker.key: "State of a muted device on this Mac.",
            DefaultsQuietMuteMarker.volumeKey: "State of a lowered volume on this Mac.",
            AccessibilityAccess.promptedKey: "Permission bookkeeping.",
            SetupLaunchPolicy.presentedKey: "Setup bookkeeping.",
            CopyOnlyPreference.key: "A choice about this Mac's Accessibility grant.",
            TypingBaselinePreference.key: "Your typing baseline, measured on this Mac.",
            CleanupSettings.Key.legacyEnabled: "Replaced by the cleanup level and only read once.",
            PillSizePreference.legacyKey: "Replaced by the pill size and only read once.",
            AchievementStore.earnedKey: "Achievement progress.",
            AchievementStore.approximateKey: "Achievement progress.",
            AchievementStore.seenKey: "Achievement progress.",
            AchievementStore.backfilledKey: "Achievement bookkeeping.",
            AchievementStore.toastedKey: "Achievement bookkeeping.",
            AchievementStore.lastToastKey: "Achievement bookkeeping.",
            AchievementStore.backfillSummaryKey: "Achievement bookkeeping.",
            AchievementStore.catchUpKey: "Achievement bookkeeping.",
            AchievementStore.levelsRecordedKey: "Achievement bookkeeping.",
            AchievementStore.counterDaysKey: "Achievement progress.",
            SettingsModel.sidebarHiddenKey: "This Mac's window layout.",
            "AppleActionOnDoubleClick": "A macOS setting the app only reads.",
            SyncPreference.key: "A file must not turn on iCloud sync.",
            SettingsSync.readKey: "Sync bookkeeping.",
            StyleSync.lostKey: "Sync bookkeeping.",
        ]
        for counter in AchievementStore.Counter.allCases { keys[counter.key] = "Achievement progress." }
        return keys
    }

    /// In the order they are applied: the dictation shortcut comes before the shortcuts that are checked against it.
    static let all: [PortableSetting] = shortcuts + input + cleanup + delivery + recording + appearance + app

    static func named(_ name: String) -> PortableSetting? { all.first { $0.name == name } }

    // MARK: Shortcuts

    private static var shortcuts: [PortableSetting] {
        var list: [PortableSetting] = [
            .make(
                dictationShortcutName, "Shortcut", keys: [ShortcutSettings.preferenceKey],
                read: { .some(ShortcutSettings.load($0)) },
                normalize: { (shortcut: DictationShortcut?) -> DictationShortcut?? in
                    guard let shortcut else { return .some(nil) }
                    let allowed =
                        shortcut.isValid && !shortcut.isDefault && ShortcutKeyNames.allows(shortcut.keyName, for: shortcut.keyCode)
                    return allowed ? .some(shortcut) : nil
                },
                describe: { $0?.displayName ?? "Fn" },
                apply: { $1.applyImportedShortcut($0) }),
            .make(
                voiceEditShortcutName, "Edit by voice shortcut", keys: [VoiceEditShortcut.preferenceKey],
                read: { VoiceEditShortcut.current($0).rawValue },
                normalize: allowed { VoiceEditShortcut(rawValue: $0) != nil },
                describe: { VoiceEditShortcut(rawValue: $0)?.displayName ?? $0 },
                apply: { value, model in
                    guard let choice = VoiceEditShortcut(rawValue: value) else { return "Unknown shortcut." }
                    model.setVoiceEditShortcut(choice)
                    return nil
                }),
        ]
        for tone in ToneShortcut.tones {
            list.append(
                .make(
                    toneShortcutName(tone), "\(tone.title) shortcut", keys: [ToneShortcut.preferenceKey(tone)],
                    read: { ToneShortcut.current(tone, in: $0).rawValue },
                    normalize: allowed { ToneShortcut.Choice(rawValue: $0) != nil },
                    describe: { ToneShortcut.Choice(rawValue: $0).map { ToneShortcut.displayName($0, tone: tone) } ?? $0 },
                    apply: { value, model in
                        guard let choice = ToneShortcut.Choice(rawValue: value) else { return "Unknown shortcut." }
                        model.setToneShortcut(choice, for: tone)
                        return model.toneShortcutNotice
                    }))
        }
        list.append(
            .make(
                translateShortcutName, "Translate shortcut", keys: [TranslateShortcut.preferenceKey],
                read: { TranslateShortcut.current($0).rawValue },
                normalize: allowed { TranslateShortcut.Choice(rawValue: $0) != nil },
                describe: { TranslateShortcut.Choice(rawValue: $0).map(TranslateShortcut.displayName) ?? $0 },
                apply: { value, model in
                    guard let choice = TranslateShortcut.Choice(rawValue: value) else { return "Unknown shortcut." }
                    model.setTranslateShortcut(choice)
                    return model.translateShortcutNotice
                }))
        return list
    }

    // MARK: Input and language

    private static var input: [PortableSetting] {
        [
            .make(
                "input.recordingMode", "Recording behavior", keys: [RecordingModePreference.key],
                read: { RecordingModePreference.current($0).rawValue },
                normalize: allowed { RecordingMode(rawValue: $0) != nil },
                describe: { $0 == RecordingMode.toggle.rawValue ? "Press to toggle" : "Hold to talk" },
                apply: { value, model in
                    guard let mode = RecordingMode(rawValue: value) else { return "Unknown recording behavior." }
                    model.setRecordingMode(mode)
                    return model.recordingModeError
                }),
            .make(
                "input.mouseButton", "Mouse button", keys: [MouseTriggerPreference.key],
                read: { MouseTriggerPreference.current($0).rawValue },
                normalize: allowed { MouseTrigger(rawValue: $0) != nil },
                describe: { MouseTrigger(rawValue: $0)?.displayName ?? $0 },
                apply: { value, model in
                    guard let trigger = MouseTrigger(rawValue: value) else { return "Unknown mouse button." }
                    model.setMouseTrigger(trigger)
                    return model.mouseTriggerError
                }),
            .make(
                "language.dictation", "Language", keys: [DictationLanguageSetting.key],
                read: { DictationLanguageSetting.load($0).pickerValue },
                normalize: allowed { DictationLanguageSetting(pickerValue: $0) != nil },
                describe: { DictationLanguage(rawValue: $0)?.englishName ?? "Auto-detect" },
                apply: { value, model in
                    guard let setting = DictationLanguageSetting(pickerValue: value) else { return "Unknown language." }
                    model.setDictationLanguage(setting)
                    return nil
                }),
            autoDetectLanguages,
            toggle(
                "language.matchKeyboard", "Match keyboard", MatchKeyboardLanguageSetting.key,
                read: MatchKeyboardLanguageSetting.isEnabled, set: { $0.setMatchKeyboardLanguage($1) }),
        ]
    }

    private static var autoDetectLanguages: PortableSetting {
        let read: (UserDefaults) -> [String]? = { (defaults: UserDefaults) -> [String]? in
            let candidates: [DictationLanguage] = DictationLanguageSetting.candidates(defaults: defaults)
            return candidates.map { (language: DictationLanguage) -> String in language.rawValue }
        }
        let normalize: ([String]) -> [String]? = { (codes: [String]) -> [String]? in
            guard !codes.isEmpty, Set(codes).count == codes.count else { return nil }
            let known: Bool = codes.allSatisfy { (code: String) -> Bool in DictationLanguage(rawValue: code) != nil }
            return known ? codes : nil
        }
        let describe: ([String]) -> String = { (codes: [String]) -> String in
            let names: [String] = codes.compactMap { (code: String) -> String? in DictationLanguage(rawValue: code)?.englishName }
            return names.joined(separator: ", ")
        }
        let differences: ([String], [String]) -> [String] = { (old: [String], new: [String]) -> [String] in
            listChanges(old, new, ordered: true) { (code: String) -> String in DictationLanguage(rawValue: code)?.englishName ?? code }
        }
        let apply: ([String], SettingsModel) -> String? = { (codes: [String], model: SettingsModel) -> String? in
            let languages: [DictationLanguage] = codes.compactMap { (code: String) -> DictationLanguage? in DictationLanguage(rawValue: code) }
            model.setAutoDetectLanguages(languages)
            return nil
        }
        return PortableSetting.make(
            "language.autoDetect", "Auto-detect languages", keys: [DictationLanguageSetting.autoDetectKey],
            read: read, normalize: normalize, describe: describe, differences: differences, apply: apply)
    }

    // MARK: Cleanup and style

    private struct Tone: Codable, Equatable {
        var capitalisation: String
        var endingPunctuation: String
        var excited: Bool

        var options: StyleOptions? {
            guard let cap = Capitalisation(rawValue: capitalisation), let end = EndingPunctuation(rawValue: endingPunctuation) else { return nil }
            return StyleOptions(capitalisation: cap, endingPunctuation: end, excited: excited)
        }
    }

    nonisolated private static func toneName(_ tone: Tone) -> String {
        if let preset = tone.options?.preset { return preset.title }
        let starts = tone.capitalisation == Capitalisation.lowercase.rawValue ? "lowercase starts" : "sentence starts"
        let stop = tone.endingPunctuation == EndingPunctuation.keep.rawValue ? "final period" : "no final period"
        return "Custom (\(starts), \(stop)\(tone.excited ? ", excited" : ""))"
    }

    private static var cleanup: [PortableSetting] {
        [
            .make(
                "cleanup.level", "Cleanup", keys: [CleanupSettings.Key.level],
                read: { CleanupSettings.load($0).level.rawValue },
                normalize: allowed { CleanupLevel(rawValue: $0) != nil },
                describe: { CleanupLevel(rawValue: $0)?.title ?? $0 },
                apply: { value, model in
                    guard let level = CleanupLevel(rawValue: value) else { return "Unknown cleanup level." }
                    model.setLevel(level)
                    return nil
                }),
            toggle(
                "cleanup.removeFillers", "Remove fillers", CleanupSettings.Key.fillers,
                read: { CleanupSettings.load($0).fillers }, set: { $0.setFillers($1) }),
            toggle(
                "cleanup.spokenCommands", "Spoken commands and lists", CleanupSettings.Key.spokenCommands,
                read: { CleanupSettings.load($0).spokenCommands }, set: { $0.setSpokenCommands($1) }),
            toggle(
                "cleanup.slashCommands", "Slash commands in coding apps", CleanupSettings.Key.slashCommands,
                read: { CleanupSettings.load($0).slashCommands }, set: { $0.setSlashCommands($1) }),
            toggle(
                "cleanup.spokenEmoji", "Say an emoji by name", CleanupSettings.Key.spokenEmoji,
                read: { CleanupSettings.load($0).spokenEmoji }, set: { $0.setSpokenEmoji($1) }),
            toggle(
                "cleanup.formatNumbers", "Format numbers", CleanupSettings.Key.numbers,
                read: { CleanupSettings.load($0).numbers }, set: { $0.setNumbers($1) }),
            .make(
                "cleanup.defaultTone", "Default tone",
                keys: [CleanupSettings.Key.capitalisation, CleanupSettings.Key.endingPunctuation, CleanupSettings.Key.excited],
                read: {
                    let style = CleanupSettings.load($0).style
                    return Tone(
                        capitalisation: style.capitalisation.rawValue, endingPunctuation: style.endingPunctuation.rawValue, excited: style.excited)
                },
                normalize: allowed { $0.options != nil },
                describe: toneName,
                apply: { tone, model in
                    guard let options = tone.options else { return "Unknown tone." }
                    // Excited has no switch of its own, so start from the preset that sets it, then set the two switches.
                    model.setTone(options.excited ? .excited : .formal)
                    model.setLowercaseStarts(options.capitalisation == .lowercase)
                    model.setDropFinalStop(options.endingPunctuation == .dropFinalFullStop)
                    return nil
                }),
            .make(
                "cleanup.instructions", "Instructions for every app", keys: [CleanupSettings.Key.instructions],
                read: { CleanupSettings.load($0).instructions },
                normalize: allowed { $0.isEmpty || CleanupInstructions.normalize($0) == $0 },
                describe: { $0.isEmpty ? "None" : quoted($0) },
                differences: { ["Now: " + ($0.isEmpty ? "None" : $0), "New: " + ($1.isEmpty ? "None" : $1)] },
                apply: { text, model in
                    model.setInstructions(text)
                    return nil
                }),
            .make(
                "style.appRules", "App and website rules", keys: [AppCleanupStyles.preferenceKey],
                read: { (try? AppCleanupStyles.load($0)).map(Rules.init) },
                normalize: { $0.normalized },
                describe: { "\(count($0.apps.count, "app")), \(count($0.websites.count, "website"))" },
                differences: ruleChanges,
                apply: { rules, model in
                    model.updateAppStyles { try rules.replace(in: &$0) }
                    return model.appStylesError
                }),
            .make(
                "style.contexts", "Style contexts", keys: [StyleContexts.preferenceKey],
                read: { defaults in
                    Dictionary(uniqueKeysWithValues: StyleContexts.load(defaults).configs.map { ($0.key.rawValue, $0.value) })
                },
                normalize: normalizedContexts,
                describe: { configs in
                    configs.isEmpty ? "Built-in lists" : "Changed: " + configs.keys.compactMap { StyleContextID(rawValue: $0)?.title }.sorted().joined(separator: ", ")
                },
                differences: contextChanges,
                apply: { configs, model in
                    model.updateAppStyles { styles in
                        styles.contexts.replaceConfigs(
                            Dictionary(uniqueKeysWithValues: configs.compactMap { key, config in StyleContextID(rawValue: key).map { ($0, config) } }))
                    }
                    return model.appStylesError
                }),
            toggle(
                "style.spokenTone", "Switch tone by voice", SpokenToneSettings.Key.enabled,
                read: { SpokenToneSettings(defaults: $0).enabled }, set: { $0.setSpokenToneEnabled($1) }),
            .make(
                "translation.target", "Translate to", keys: [TranslateShortcut.targetKey],
                read: { TranslateShortcut.targetIdentifier($0) ?? "" },
                normalize: allowed { $0.isEmpty || ($0.count <= 35 && $0.wholeMatch(of: /[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*/) != nil) },
                describe: { $0.isEmpty ? "Not set" : DictationLanguage.name(forAppleIdentifier: $0) ?? $0 },
                apply: { identifier, model in
                    model.setTranslateTarget(identifier)
                    return nil
                }),
        ]
    }

    private struct AppRule: Codable, Equatable {
        var bundleID: String
        var appName: String
        var capitalisation: String?
        var endingPunctuation: String?
        var excited: Bool?
        var level: String?
        var instructions: String?
    }

    private struct SiteRule: Codable, Equatable {
        var domain: String
        var capitalisation: String?
        var endingPunctuation: String?
        var excited: Bool?
        var level: String?
        var instructions: String?
    }

    private struct Rules: Codable, Equatable {
        var apps: [AppRule]
        var websites: [SiteRule]

        init(_ styles: AppCleanupStyles) {
            apps = styles.entries.map {
                AppRule(
                    bundleID: $0.bundleID, appName: $0.appName, capitalisation: $0.style?.capitalisation.rawValue,
                    endingPunctuation: $0.style?.endingPunctuation.rawValue, excited: $0.style?.excited == true ? true : nil,
                    level: $0.level?.rawValue, instructions: $0.instructions)
            }
            websites = styles.websites.map {
                SiteRule(
                    domain: $0.domain, capitalisation: $0.style?.capitalisation.rawValue,
                    endingPunctuation: $0.style?.endingPunctuation.rawValue, excited: $0.style?.excited == true ? true : nil,
                    level: $0.level?.rawValue, instructions: $0.instructions)
            }
        }

        private struct Unreadable: LocalizedError {
            var errorDescription: String? { "A rule in the file couldn't be read." }
        }

        private static func parts(
            _ capitalisation: String?, _ ending: String?, _ excited: Bool?, _ level: String?
        ) throws -> (StyleOptions?, CleanupLevel?) {
            var style: StyleOptions?
            if capitalisation != nil || ending != nil || excited == true {
                guard let cap = capitalisation.flatMap(Capitalisation.init(rawValue:)), let end = ending.flatMap(EndingPunctuation.init(rawValue:))
                else { throw Unreadable() }
                style = StyleOptions(capitalisation: cap, endingPunctuation: end, excited: excited ?? false)
            }
            guard let level else { return (style, nil) }
            guard let parsed = CleanupLevel(rawValue: level) else { throw Unreadable() }
            return (style, parsed)
        }

        /// Swaps every app and website rule in `styles` for these, leaving its contexts alone.
        func replace(in styles: inout AppCleanupStyles) throws {
            for id in styles.entries.map(\.bundleID) { styles.remove(bundleID: id) }
            for domain in styles.websites.map(\.domain) { styles.removeWebsite(domain: domain) }
            for app in apps {
                let (style, level) = try Self.parts(app.capitalisation, app.endingPunctuation, app.excited, app.level)
                try styles.set(bundleID: app.bundleID, appName: app.appName, style: style, level: level, instructions: app.instructions)
            }
            for site in websites {
                let (style, level) = try Self.parts(site.capitalisation, site.endingPunctuation, site.excited, site.level)
                try styles.setWebsite(domain: site.domain, style: style, level: level, instructions: site.instructions)
            }
        }

        /// The rules in the order they are saved, or nil when saving them would change or drop any of them.
        var normalized: Rules? {
            var styles = AppCleanupStyles()
            guard (try? replace(in: &styles)) != nil else { return nil }
            let saved = Rules(styles)
            var given = self
            for index in given.apps.indices where given.apps[index].excited == false { given.apps[index].excited = nil }
            for index in given.websites.indices where given.websites[index].excited == false { given.websites[index].excited = nil }
            guard given.apps.sorted(by: { $0.bundleID < $1.bundleID }) == saved.apps.sorted(by: { $0.bundleID < $1.bundleID }),
                given.websites.sorted(by: { $0.domain < $1.domain }) == saved.websites.sorted(by: { $0.domain < $1.domain })
            else { return nil }
            return saved
        }
    }

    /// One app or website rule in words.
    private struct RuleWords {
        let key: String
        let title: String
        let tone: String
        let level: String
        let instructions: String

        init(
            key: String, title: String, capitalisation: String?, ending: String?, excited: Bool?, level: String?, instructions: String?
        ) {
            self.key = key
            self.title = title
            if let capitalisation, let ending {
                tone = toneName(Tone(capitalisation: capitalisation, endingPunctuation: ending, excited: excited ?? false))
            } else {
                tone = "Default"
            }
            self.level = level.flatMap(CleanupLevel.init(rawValue:))?.title ?? "Default"
            self.instructions = instructions.map { "\u{201C}\($0)\u{201D}" } ?? "None"
        }

        static func all(_ rules: Rules) -> [RuleWords] {
            rules.apps.map {
                RuleWords(
                    key: "app:" + $0.bundleID, title: "app \($0.appName) (\($0.bundleID))", capitalisation: $0.capitalisation,
                    ending: $0.endingPunctuation, excited: $0.excited, level: $0.level, instructions: $0.instructions)
            }
                + rules.websites.map {
                    RuleWords(
                        key: "site:" + $0.domain, title: "website \($0.domain)", capitalisation: $0.capitalisation,
                        ending: $0.endingPunctuation, excited: $0.excited, level: $0.level, instructions: $0.instructions)
                }
        }

        var summary: String { "tone \(tone), cleanup \(level), instructions \(instructions)" }
    }

    private static func ruleChanges(_ old: Rules, _ new: Rules) -> [String] {
        let before = RuleWords.all(old)
        let after = RuleWords.all(new)
        let saved = Dictionary(uniqueKeysWithValues: before.map { ($0.key, $0) })
        let incoming = Set(after.map(\.key))
        var lines: [String] = []
        for rule in after {
            guard let was = saved[rule.key] else {
                lines.append("Add \(ShownText.line(rule.title)): \(rule.summary)")
                continue
            }
            guard was.title != rule.title || was.summary != rule.summary else { continue }
            func field(_ name: String, _ old: String, _ new: String) -> String { old == new ? "\(name) \(new)" : "\(name) \(old) \u{2192} \(new)" }
            let renamed = was.title == rule.title ? "" : " (was \(ShownText.line(was.title)))"
            lines.append(
                "Change \(ShownText.line(rule.title))\(renamed): " + field("tone", was.tone, rule.tone) + ", " + field("cleanup", was.level, rule.level) + ", "
                    + field("instructions", was.instructions, rule.instructions))
        }
        lines += before.filter { !incoming.contains($0.key) }.map { "Remove \(ShownText.line($0.title)): \($0.summary)" }
        return lines
    }

    private static func contextChanges(_ old: [String: StyleContextConfig], _ new: [String: StyleContextConfig]) -> [String] {
        var lines: [String] = []
        for id in StyleContextID.allCases {
            let was = old[id.rawValue] ?? StyleContextConfig()
            let now = new[id.rawValue] ?? StyleContextConfig()
            guard was != now else { continue }
            func tone(_ config: StyleContextConfig) -> String {
                (config.tone.flatMap(StylePreset.init(rawValue:)) ?? id.builtInTone)?.title ?? "Default"
            }
            func level(_ config: StyleContextConfig) -> String {
                config.level.flatMap(CleanupLevel.init(rawValue:))?.title ?? "Same as everywhere"
            }
            func field(_ name: String, _ old: String, _ new: String) -> String { old == new ? "\(name) \(new)" : "\(name) \(old) \u{2192} \(new)" }
            func line(_ text: String) { lines.append("\(id.title): \(ShownText.line(text))") }
            line(field("tone", tone(was), tone(now)) + ", " + field("cleanup", level(was), level(now)))
            let count = lines.count
            let oldNames = Dictionary(was.apps.map { ($0.bundleID, $0.appName) }) { first, _ in first }
            let newNames = Dictionary(now.apps.map { ($0.bundleID, $0.appName) }) { first, _ in first }
            for app in now.apps {
                if let name = oldNames[app.bundleID] {
                    if name != app.appName { line("rename app \(name) to \(app.appName) (\(app.bundleID))") }
                } else {
                    line("add app \(app.appName) (\(app.bundleID))")
                }
            }
            for app in was.apps where newNames[app.bundleID] == nil { line("remove app \(app.appName) (\(app.bundleID))") }
            for site in now.sites where !was.sites.contains(site) { line("add website \(site)") }
            for site in was.sites where !now.sites.contains(site) { line("remove website \(site)") }
            for mark in now.removed where !was.removed.contains(mark) { line("take out built-in \(builtInName(mark, in: id))") }
            for mark in was.removed where !now.removed.contains(mark) { line("put back built-in \(builtInName(mark, in: id))") }
            if lines.count == count, was.apps != now.apps || was.sites != now.sites || was.removed != now.removed {
                line("same apps and websites in a different order")
            }
        }
        return lines
    }

    /// A context's `removed` mark as the name on the Style page.
    private static func builtInName(_ mark: String, in id: StyleContextID) -> String {
        let builtIns = StyleContexts.builtIns(id)
        if let member = builtIns.first(where: { $0.id == mark }) { return member.name }
        guard mark.hasPrefix("key:") else { return mark }
        let key = String(mark.dropFirst(4))
        return builtIns.first { $0.keys.contains(key) }.map { "\($0.name) (\(key))" } ?? key
    }

    private static func normalizedContexts(_ configs: [String: StyleContextConfig]) -> [String: StyleContextConfig]? {
        var apps = Set<String>()
        var sites = Set<String>()
        for (key, config) in configs {
            guard let id = StyleContextID(rawValue: key) else { return nil }
            if let level = config.level, CleanupLevel(rawValue: level) == nil { return nil }
            if let tone = config.tone, !id.hasList || StylePreset(rawValue: tone) == nil { return nil }
            if !id.hasList, !config.removed.isEmpty || !config.apps.isEmpty || !config.sites.isEmpty { return nil }
            for app in config.apps {
                // An app rule with no name is refused too.
                guard isAppID(app.bundleID), apps.insert(app.bundleID).inserted,
                    !app.appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { return nil }
            }
            for site in config.sites {
                guard AppCleanupStyles.normalizedDomain(site) == site, sites.insert(site).inserted else { return nil }
            }
        }
        return configs.filter { !$0.value.isDefault }
    }

    // MARK: Delivery

    private static var delivery: [PortableSetting] {
        [
            .make(
                "send.shortcut", "Send shortcut", keys: [SendAfterInsertSettings.Key.chord],
                read: { SendAfterInsertSettings(defaults: $0).chord.rawValue },
                normalize: allowed { SendChord(rawValue: $0) != nil },
                describe: { SendChord(rawValue: $0)?.label ?? $0 },
                apply: { value, model in
                    guard let chord = SendChord(rawValue: value) else { return "Unknown send shortcut." }
                    model.setSendChord(chord)
                    return nil
                }),
            .make(
                "send.apps", "Send after inserting", keys: [SendAfterInsertSettings.Key.bundleIDs],
                read: { SendAfterInsertSettings(defaults: $0).bundleIDs.sorted() },
                normalize: normalizedBundleIDs, describe: listed, differences: { listChanges($0, $1) { $0 } },
                apply: { ids, model in
                    for id in model.sendAfterInsertBundleIDs where !ids.contains(id) { model.removeSendAfterInsert(bundleID: id) }
                    for id in ids where !model.sendAfterInsertBundleIDs.contains(id) { model.addSendAfterInsert(bundleID: id) }
                    return nil
                }),
            // The phrases go first, so turning send by voice on never listens for the old ones.
            .make(
                "send.byVoicePhrases", "Phrases", keys: [SendAfterInsertSettings.Key.spokenSendPhrases],
                read: { SendAfterInsertSettings(defaults: $0).spokenSendPhrases },
                normalize: allowed { SendAfterInsertSettings.phrases(typed: $0.joined(separator: ",")) == $0 },
                describe: { $0.isEmpty ? "None" : $0.joined(separator: ", ") },
                differences: { listChanges($0, $1) { "\u{201C}\($0)\u{201D}" } },
                apply: { phrases, model in
                    model.setSpokenSendPhrases(phrases.joined(separator: ","))
                    return nil
                }),
            toggle(
                "send.byVoice", "Say a phrase at the end to send", SendAfterInsertSettings.Key.spokenSendEnabled,
                read: { SendAfterInsertSettings(defaults: $0).spokenSendEnabled }, set: { $0.setSpokenSendEnabled($1) }),
            .make(
                "delivery.typedApps", "Type instead of paste", keys: [TypedDeliverySettings.Key.bundleIDs],
                read: { TypedDeliverySettings(defaults: $0).bundleIDs.sorted() },
                normalize: normalizedBundleIDs, describe: listed, differences: { listChanges($0, $1) { $0 } },
                apply: { ids, model in
                    for id in model.typedDeliveryBundleIDs where !ids.contains(id) { model.removeTypedDelivery(bundleID: id) }
                    for id in ids where !model.typedDeliveryBundleIDs.contains(id) { model.addTypedDelivery(bundleID: id) }
                    return nil
                }),
            .make(
                "delivery.formattedApps", "Paste with formatting", keys: [FormattedPasteSettings.Key.bundleIDs],
                read: { FormattedPasteSettings(defaults: $0).bundleIDs.sorted() },
                normalize: normalizedBundleIDs, describe: listed, differences: { listChanges($0, $1) { $0 } },
                apply: { ids, model in
                    for id in model.formattedPasteBundleIDs where !ids.contains(id) { model.removeFormattedPaste(bundleID: id) }
                    for id in ids where !model.formattedPasteBundleIDs.contains(id) { model.addFormattedPaste(bundleID: id) }
                    return nil
                }),
            splitPasteTerminals,
        ]
    }

    private static var splitPasteTerminals: PortableSetting {
        let read: (UserDefaults) -> [String]? = { (defaults: UserDefaults) -> [String]? in
            let supported: [String] = PasteSettings.supportedTerminals.map { $0.bundleID }
            let enabled: [String] = supported.filter { (id: String) -> Bool in PasteSettings.chunksEnabled(id, defaults: defaults) }
            return enabled.sorted()
        }
        let normalize: ([String]) -> [String]? = { (ids: [String]) -> [String]? in
            guard Set(ids).count == ids.count else { return nil }
            let supported: Bool = ids.allSatisfy { (id: String) -> Bool in PasteSettings.supportsChunking(id) }
            return supported ? ids.sorted() : nil
        }
        let describe: ([String]) -> String = { (ids: [String]) -> String in
            let chosen = PasteSettings.supportedTerminals.filter { ids.contains($0.bundleID) }
            let names: [String] = chosen.map { $0.name }
            return names.isEmpty ? "None" : names.joined(separator: ", ")
        }
        let differences: ([String], [String]) -> [String] = { (old: [String], new: [String]) -> [String] in
            listChanges(old, new) { (id: String) -> String in
                let terminal = PasteSettings.supportedTerminals.first { $0.bundleID == id }
                return terminal?.name ?? id
            }
        }
        let apply: ([String], SettingsModel) -> String? = { (ids: [String], model: SettingsModel) -> String? in
            for terminal in PasteSettings.supportedTerminals {
                let chunks: Bool = ids.contains(terminal.bundleID)
                model.setChunks(chunks, bundleID: terminal.bundleID)
            }
            return nil
        }
        return PortableSetting.make(
            "delivery.splitPasteTerminals", "Split long pastes in these terminals", keys: [PasteSettings.key],
            read: read, normalize: normalize, describe: describe, differences: differences, apply: apply)
    }

    // MARK: Recording and recognition

    private static var recording: [PortableSetting] {
        [
            toggle("recording.sounds", "Recording sounds", SoundPreference.key, read: SoundPreference.isEnabled, set: { $0.setSounds($1) }),
            toggle(
                "recording.liveWords", "Live words", LivePreviewPreference.key,
                read: LivePreviewPreference.isEnabled, set: { $0.setLivePreview($1) }),
            .make(
                "recording.quietOtherAudio", "Quiet other audio", keys: [QuietAudioPreference.key, QuietAudioPreference.modeKey],
                read: { QuietAudioPreference.mode($0).rawValue },
                normalize: allowed { QuietAudioMode(rawValue: $0) != nil },
                describe: { QuietAudioMode(rawValue: $0)?.label ?? $0 },
                apply: { value, model in
                    guard let mode = QuietAudioMode(rawValue: value) else { return "Unknown mode." }
                    model.setQuietAudioMode(mode)
                    return nil
                }),
            .make(
                "recording.keepBluetoothMicReady", "Keep Bluetooth mic ready", keys: [BluetoothMicReady.key],
                read: { BluetoothMicReady.current($0).rawValue },
                normalize: allowed { BluetoothMicReady(rawValue: $0) != nil },
                describe: { BluetoothMicReady(rawValue: $0)?.label ?? $0 },
                apply: { value, model in
                    guard let ready = BluetoothMicReady(rawValue: value) else { return "Unknown duration." }
                    model.microphone.setReady(ready)
                    return nil
                }),
            toggle(
                "recognition.boostSavedWords", "Boost saved words", VocabularyBoostSetting.key,
                read: VocabularyBoostSetting.isEnabled, set: { $0.setBoostSavedWords($1) }),
            toggle(
                "recognition.learnFromCorrections", "Learn from my corrections", CorrectionSettings.key,
                read: CorrectionSettings.isEnabled, set: { $0.setLearnCorrections($1) }),
            toggle(
                "recognition.namesOnScreen", "Names on screen", ContextNamesSetting.key,
                read: ContextNamesSetting.isEnabled, set: { $0.setContextNames($1) }),
            toggle(
                "recognition.editorCodeNames", "Code names from your editor", EditorHintsSetting.key,
                read: EditorHintsSetting.isEnabled, set: { $0.setEditorHints($1) }),
            .make(
                "files.identifySpeakers", "Identify speakers", keys: [FileTranscriptionQueue.identifySpeakersKey],
                read: { $0.bool(forKey: FileTranscriptionQueue.identifySpeakersKey) },
                normalize: { $0 }, describe: onOff,
                apply: { $1.applyImportedSpeakers($0) }),
        ]
    }

    // MARK: Appearance

    private struct Font: Codable, Equatable {
        var choice: String
        var family: String?

        init(_ font: TextFontChoice) {
            switch font {
            case .systema: choice = "systema"
            case .system: choice = "system"
            case .rounded: choice = "rounded"
            case .serif: choice = "serif"
            case .mono: choice = "mono"
            case .custom(let name): (choice, family) = ("custom", name)
            }
        }

        var font: TextFontChoice? {
            if choice == "custom" { return family.flatMap { isFamilyName($0) ? .custom($0) : nil } }
            return family == nil ? TextFontChoice.standard.first { Font($0).choice == choice } : nil
        }
    }

    nonisolated private static func isFamilyName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 200 && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static var appearance: [PortableSetting] {
        [
            .make(
                "pill.style", "Pill style", keys: [PillSkinPreference.key],
                read: { PillSkinPreference.current($0).rawValue },
                normalize: allowed { PillSkinKind(rawValue: $0) != nil },
                describe: { PillSkinKind(rawValue: $0)?.title ?? $0 },
                apply: { value, model in
                    guard let skin = PillSkinKind(rawValue: value) else { return "Unknown pill style." }
                    model.setSkin(skin)
                    return nil
                }),
            .make(
                "pill.size", "Pill size", keys: [PillSizePreference.key],
                read: { PillSizePreference.current($0).rawValue },
                normalize: allowed { PillSize(rawValue: $0) != nil },
                describe: { PillSize(rawValue: $0)?.title ?? $0 },
                apply: { value, model in
                    guard let size = PillSize(rawValue: value) else { return "Unknown pill size." }
                    model.setPillSize(size)
                    return nil
                }),
            .make(
                "pill.position", "Pill position", keys: [PillPositionPreference.key],
                read: { PillPositionPreference.current($0).rawValue },
                normalize: allowed { PillPosition(rawValue: $0) != nil },
                describe: { PillPosition(rawValue: $0)?.title ?? $0 },
                apply: { value, model in
                    guard let position = PillPosition(rawValue: value) else { return "Unknown pill position." }
                    model.setPillPosition(position)
                    return nil
                }),
            .make(
                "pill.readoutColour", "Readout color", keys: [PillReadoutPreference.key],
                read: { PillReadoutPreference.current($0).rawValue },
                normalize: allowed { PillReadoutColour(rawValue: $0) != nil },
                describe: { PillReadoutColour(rawValue: $0)?.title ?? $0 },
                apply: { value, model in
                    guard let colour = PillReadoutColour(rawValue: value) else { return "Unknown color." }
                    model.setReadoutColour(colour)
                    return nil
                }),
            .make(
                "text.font", "Text font", keys: [TextFontPreference.key, TextFontPreference.familyKey],
                read: { Font(TextFontPreference.current($0)) },
                normalize: allowed { $0.font != nil },
                describe: { $0.font?.title ?? "" },
                apply: { value, model in
                    guard let font = value.font else { return "Unknown font." }
                    model.setFont(font)
                    return nil
                }),
            toggle(
                "text.overrideFonts", "Override individual fonts", TextFontOverrides.enabledKey,
                read: { TextFontOverrides.load($0).enabled }, set: { $0.setFontOverridesEnabled($1) }),
            .make(
                "text.roleFonts", "Fonts for each part", keys: [TextFontOverrides.familiesKey],
                read: { Dictionary(uniqueKeysWithValues: TextFontOverrides.load($0).families.map { ($0.key.rawValue, $0.value) }) },
                normalize: allowed { families in families.allSatisfy { FontGroup(rawValue: $0.key) != nil && isFamilyName($0.value) } },
                describe: { families in
                    let parts = FontGroup.allCases.compactMap { group in families[group.rawValue].map { "\(group.title): \($0)" } }
                    return parts.isEmpty ? "Base font" : parts.joined(separator: ", ")
                },
                differences: { old, new in
                    FontGroup.allCases.compactMap { group in
                        let was = old[group.rawValue] ?? "Base font"
                        let now = new[group.rawValue] ?? "Base font"
                        return was == now ? nil : ShownText.line("\(group.title): \(was) \u{2192} \(now)")
                    }
                },
                apply: { families, model in
                    for group in FontGroup.allCases { model.setFontFamily(families[group.rawValue], for: group) }
                    return nil
                }),
        ]
    }

    // MARK: App

    private static var app: [PortableSetting] {
        [
            .make(
                "app.showInDock", "Show in Dock", keys: [DockIconMode.key],
                read: { DockIconMode.current($0).rawValue },
                normalize: allowed { DockIconMode(rawValue: $0) != nil },
                describe: { DockIconMode(rawValue: $0)?.label ?? $0 },
                apply: { value, model in
                    guard let mode = DockIconMode(rawValue: value) else { return "Unknown Dock setting." }
                    model.setDockIconMode(mode)
                    return nil
                }),
            toggle(
                "app.easyReader", "Easy Reader", SettingsModel.easyReaderKey,
                read: { $0.bool(forKey: SettingsModel.easyReaderKey) }, set: { $0.setEasyReader($1) }),
            toggle(
                "app.advancedOptions", "Advanced options", SettingsModel.advancedOptionsKey,
                read: { $0.bool(forKey: SettingsModel.advancedOptionsKey) }, set: { $0.setAdvancedOptions($1) }),
            toggle(
                "trophies.achievements", "Trophies", AchievementStore.enabledKey,
                read: { AchievementStore(defaults: $0).isEnabled }, set: { $0.stats.setAchievementsEnabled($1) }),
            toggle(
                "trophies.hideShelf", "Hide trophies", AchievementStore.shelfHiddenKey,
                read: { AchievementStore(defaults: $0).isShelfHidden }, set: { $0.stats.achievements.setShelfHidden($1, isSeen: false) }),
        ]
    }

    // MARK: Helpers

    private static func toggle(
        _ name: String, _ label: String, _ key: String, read: @escaping (UserDefaults) -> Bool,
        set: @escaping (SettingsModel, Bool) -> Void
    ) -> PortableSetting {
        .make(
            name, label, keys: [key], read: { read($0) }, normalize: { $0 }, describe: onOff,
            apply: { value, model in
                set(model, value)
                return nil
            })
    }

    private static func allowed<T>(_ check: @escaping (T) -> Bool) -> (T) -> T? {
        { check($0) ? $0 : nil }
    }

    private static func onOff(_ value: Bool) -> String { value ? "On" : "Off" }

    private static func count(_ value: Int, _ noun: String) -> String { "\(value) \(noun)\(value == 1 ? "" : "s")" }

    private static func quoted(_ text: String) -> String { "\u{201C}\(text)\u{201D}" }

    private static func listed(_ ids: [String]) -> String { ids.isEmpty ? "None" : ids.joined(separator: ", ") }

    /// `ordered` is for a list whose order does something: the first auto-detect language is the fallback.
    private static func listChanges(
        _ old: [String], _ new: [String], ordered: Bool = false, _ name: (String) -> String
    ) -> [String] {
        let had = Set(old)
        let has = Set(new)
        func shown(_ item: String) -> String { ShownText.line(name(item)) }
        func all(_ items: [String]) -> String { items.map(shown).joined(separator: ", ") }
        var lines = new.filter { !had.contains($0) }.map { "Add " + shown($0) } + old.filter { !has.contains($0) }.map { "Remove " + shown($0) }
        if lines.isEmpty { return ["Now: " + all(old), "New: " + all(new)] }
        if ordered, old.first != new.first || old.filter(has.contains) != new.filter(had.contains) {
            lines.append("New order: " + all(new))
        }
        return lines
    }

    /// What Send after inserting, Type instead of paste, Paste with formatting and the Style contexts save: whatever an app calls itself. The
    /// app rules are stricter and check their own.
    private static func isAppID(_ id: String) -> Bool {
        !id.isEmpty && !id.unicodeScalars.contains { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }
    }

    private static func normalizedBundleIDs(_ ids: [String]) -> [String]? {
        Set(ids).count == ids.count && ids.allSatisfy(isAppID) ? ids.sorted() : nil
    }
}
