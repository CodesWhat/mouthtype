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
    /// A validated value in words, for the import preview.
    let describe: (SettingsValue) -> String
    /// Applies a validated value through the setter the Settings window uses. Returns why it wasn't applied, or nil.
    let apply: (SettingsValue, SettingsModel) -> String?

    /// `normalize` gives the value as it would be saved, or nil when it isn't allowed.
    static func make<T: Codable>(
        _ name: String, _ label: String, keys: [String], read: @escaping (UserDefaults) -> T?,
        normalize: @escaping (T) -> T?, describe: @escaping (T) -> String,
        apply: @escaping (T, SettingsModel) -> String?
    ) -> PortableSetting {
        PortableSetting(
            name: name, label: label, keys: keys,
            read: { read($0).flatMap { SettingsValue.encoding($0) } },
            validate: { $0.decoded(as: T.self).flatMap(normalize).flatMap { SettingsValue.encoding($0) } },
            describe: { $0.decoded(as: T.self).map(describe) ?? "" },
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
            AudioRetentionPreference.ageKey: "Importing it could delete saved audio.",
            AudioRetentionPreference.sizeKey: "Importing it could delete saved audio.",
            TextRetentionPreference.key: "Importing it could delete saved history.",
            HistoryPauseSetting.key: "Importing it could stop history being saved.",
            FnRemapCoordinator.preferenceKey: "Changes the keyboard system-wide.",
            FnRemap.markerKey: "State of the system-wide keyboard remap.",
            FnRemap.originalKey: "State of the system-wide keyboard remap.",
            FnRemap.originalWasUnsetKey: "State of the system-wide keyboard remap.",
            PreferredMicrophone.defaultsKey: "This Mac's hardware.",
            MicrophonePriority.defaultsKey: "This Mac's hardware.",
            DefaultsQuietMuteMarker.key: "State of a muted device on this Mac.",
            DefaultsQuietMuteMarker.volumeKey: "State of a lowered volume on this Mac.",
            SendAfterInsertSettings.Key.spokenSendEnabled: "Send by voice is turned on by hand on each Mac.",
            SendAfterInsertSettings.Key.spokenSendPhrases: "Send by voice is set up by hand on each Mac.",
            AccessibilityAccess.promptedKey: "Permission bookkeeping.",
            SetupLaunchPolicy.presentedKey: "Setup bookkeeping.",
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
            AchievementStore.counterDaysKey: "Achievement progress.",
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
                    return shortcut.isValid && !shortcut.isDefault ? .some(shortcut) : nil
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
            .make(
                "language.autoDetect", "Auto-detect languages", keys: [DictationLanguageSetting.autoDetectKey],
                read: { DictationLanguageSetting.candidates(defaults: $0).map(\.rawValue) },
                normalize: allowed { codes in
                    !codes.isEmpty && Set(codes).count == codes.count && codes.allSatisfy { DictationLanguage(rawValue: $0) != nil }
                },
                describe: { $0.compactMap { DictationLanguage(rawValue: $0)?.englishName }.joined(separator: ", ") },
                apply: { codes, model in
                    model.setAutoDetectLanguages(codes.compactMap { DictationLanguage(rawValue: $0) })
                    return nil
                }),
            toggle(
                "language.matchKeyboard", "Match keyboard", MatchKeyboardLanguageSetting.key,
                read: MatchKeyboardLanguageSetting.isEnabled, set: { $0.setMatchKeyboardLanguage($1) }),
        ]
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
                describe: { tone in
                    if let preset = tone.options?.preset { return preset.title }
                    let starts = tone.capitalisation == Capitalisation.lowercase.rawValue ? "lowercase starts" : "sentence starts"
                    let stop = tone.endingPunctuation == EndingPunctuation.keep.rawValue ? "final full stop" : "no final full stop"
                    return "Custom (\(starts), \(stop)\(tone.excited ? ", excited" : ""))"
                },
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
                apply: { text, model in
                    model.setInstructions(text)
                    return nil
                }),
            .make(
                "style.appRules", "App and website rules", keys: [AppCleanupStyles.preferenceKey],
                read: { (try? AppCleanupStyles.load($0)).map(Rules.init) },
                normalize: { $0.normalized },
                describe: { "\(count($0.apps.count, "app")), \(count($0.websites.count, "website"))" },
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
                describe: { $0.isEmpty ? "Not set" : Locale.current.localizedString(forIdentifier: $0) ?? $0 },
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

    private static func normalizedContexts(_ configs: [String: StyleContextConfig]) -> [String: StyleContextConfig]? {
        var apps = Set<String>()
        var sites = Set<String>()
        for (key, config) in configs {
            guard let id = StyleContextID(rawValue: key) else { return nil }
            if let level = config.level, CleanupLevel(rawValue: level) == nil { return nil }
            if let tone = config.tone, !id.hasList || StylePreset(rawValue: tone) == nil { return nil }
            if !id.hasList, !config.removed.isEmpty || !config.apps.isEmpty || !config.sites.isEmpty { return nil }
            for app in config.apps {
                guard isBundleID(app.bundleID), !app.appName.isEmpty, apps.insert(app.bundleID).inserted else { return nil }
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
                normalize: normalizedBundleIDs, describe: listed,
                apply: { ids, model in
                    for id in model.sendAfterInsertBundleIDs where !ids.contains(id) { model.removeSendAfterInsert(bundleID: id) }
                    for id in ids where !model.sendAfterInsertBundleIDs.contains(id) { model.addSendAfterInsert(bundleID: id) }
                    return nil
                }),
            .make(
                "delivery.typedApps", "Type instead of paste", keys: [TypedDeliverySettings.Key.bundleIDs],
                read: { TypedDeliverySettings(defaults: $0).bundleIDs.sorted() },
                normalize: normalizedBundleIDs, describe: listed,
                apply: { ids, model in
                    for id in model.typedDeliveryBundleIDs where !ids.contains(id) { model.removeTypedDelivery(bundleID: id) }
                    for id in ids where !model.typedDeliveryBundleIDs.contains(id) { model.addTypedDelivery(bundleID: id) }
                    return nil
                }),
            .make(
                "delivery.splitPasteTerminals", "Split long pastes in these terminals", keys: [PasteSettings.key],
                read: { defaults in
                    PasteSettings.supportedTerminals.map(\.bundleID).filter { PasteSettings.chunksEnabled($0, defaults: defaults) }.sorted()
                },
                normalize: { ids in
                    Set(ids).count == ids.count && ids.allSatisfy(PasteSettings.supportsChunking) ? ids.sorted() : nil
                },
                describe: { ids in
                    let names = PasteSettings.supportedTerminals.filter { ids.contains($0.bundleID) }.map(\.name)
                    return names.isEmpty ? "None" : names.joined(separator: ", ")
                },
                apply: { ids, model in
                    for terminal in PasteSettings.supportedTerminals { model.setChunks(ids.contains(terminal.bundleID), bundleID: terminal.bundleID) }
                    return nil
                }),
        ]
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
                "pill.readoutColour", "Readout colour", keys: [PillReadoutPreference.key],
                read: { PillReadoutPreference.current($0).rawValue },
                normalize: allowed { PillReadoutColour(rawValue: $0) != nil },
                describe: { PillReadoutColour(rawValue: $0)?.title ?? $0 },
                apply: { value, model in
                    guard let colour = PillReadoutColour(rawValue: value) else { return "Unknown colour." }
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
                "trophies.achievements", "Achievements", AchievementStore.enabledKey,
                read: { AchievementStore(defaults: $0).isEnabled }, set: { $0.stats.setAchievementsEnabled($1) }),
            toggle(
                "trophies.hideShelf", "Hide trophies", AchievementStore.shelfHiddenKey,
                read: { AchievementStore(defaults: $0).isShelfHidden }, set: { $0.stats.achievements.setShelfHidden($1) }),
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

    private static func quoted(_ text: String) -> String {
        "\u{201C}" + (text.count > 60 ? text.prefix(60) + "\u{2026}" : text[...]) + "\u{201D}"
    }

    private static func listed(_ ids: [String]) -> String {
        if ids.isEmpty { return "None" }
        return ids.count > 3 ? count(ids.count, "app") : ids.joined(separator: ", ")
    }

    private static func isBundleID(_ id: String) -> Bool {
        var probe = AppCleanupStyles()
        guard (try? probe.set(bundleID: id, appName: "App", style: nil, level: .off)) != nil else { return false }
        return probe.entries.first?.bundleID == id
    }

    private static func normalizedBundleIDs(_ ids: [String]) -> [String]? {
        Set(ids).count == ids.count && ids.allSatisfy(isBundleID) ? ids.sorted() : nil
    }
}
