import MouthtypeCore
import SwiftUI

/// Every row the Settings panel can show. A row can only be drawn through one of these, so whatever is on a page is also searchable.
enum SettingID: Hashable {
    case shortcut, recordingBehavior, language, autoDetect, matchKeyboard, mouseButton, triggerKey, sounds, liveWords, quietAudio
    case microphone, inputs, bluetoothReady, microphoneTest, microphonePriority, priorityFallback
    case launchAtLogin, showInDock, iCloudSync, syncStatus, deleteFromCloud, autoUpdates, updates, achievements
    case microphonePermission, accessibilityPermission, speechModel, cleanupModel, shortcutListener, howDictationWorks, globeKey
    case savedSpellings, phraseReplacements, speed, setup, status
    case pauseHistory, keepText, keepAudio, audioSize, importHistory, importedHistory, clearHistory
    case boostWords, learnCorrections, editorNames, screenNames
    case fillers, spokenCommands, slashCommands, spokenEmoji, numbers, lowercaseStarts, finalStop
    case splitPastes
    case terminal(String)
    case sendShortcut, sendApps, spokenSend, spokenPhrases, typedApps, formattedApps
    case dictionaryFile, remapFn, runScript, includeText, exportSettings, importSettings
    case advancedOptions, easyReader

    /// Page order, which is also the order search results come in.
    static var all: [SettingID] {
        let head: [SettingID] = [
            .shortcut, .recordingBehavior, .language, .autoDetect, .matchKeyboard, .mouseButton, .triggerKey, .sounds, .liveWords, .quietAudio,
            .microphone, .inputs, .bluetoothReady, .microphoneTest, .microphonePriority, .priorityFallback,
            .launchAtLogin, .showInDock, .iCloudSync, .syncStatus, .deleteFromCloud, .autoUpdates, .updates, .achievements,
            .microphonePermission, .accessibilityPermission, .speechModel, .cleanupModel, .shortcutListener, .howDictationWorks,
            .globeKey, .savedSpellings, .phraseReplacements, .speed, .setup, .status,
            .pauseHistory, .keepText, .keepAudio, .audioSize, .importHistory, .importedHistory, .clearHistory,
            .boostWords, .learnCorrections, .editorNames, .screenNames,
            .fillers, .spokenCommands, .slashCommands, .spokenEmoji, .numbers, .lowercaseStarts, .finalStop, .splitPastes,
        ]
        let tail: [SettingID] = [
            .sendShortcut, .sendApps, .spokenSend, .spokenPhrases, .typedApps, .formattedApps,
            .dictionaryFile, .remapFn, .runScript, .includeText, .exportSettings, .importSettings, .advancedOptions, .easyReader,
        ]
        return head + PasteSettings.supportedTerminals.map { .terminal($0.bundleID) } + tail
    }
}

/// One setting's words: what its row shows, and what search reads.
struct SettingEntry: Identifiable {
    let id: SettingID
    /// Nil for the two switches at the foot of the panel.
    let page: SettingsModalPage?
    let section: String
    let title: String
    var detail = ""
    /// Words searched but not drawn in the row: a section's footnote, an info popover, a name the setting used to go by.
    var keywords = ""
    /// The row to show for this setting. Differs from `id` while the setting is hidden behind the one that turns it on.
    var anchor: SettingID
    /// The detail reports a failure the app calls serious, so the row draws it as an error.
    var failed = false

    var place: String {
        guard let page else { return "Bottom of this panel" }
        return section.isEmpty ? page.title : "\(page.title) \u{00B7} \(section)"
    }
}

/// The notes under the sections and lists. The page draws each one and search reads it, so they can't drift apart.
enum SettingsFootnote {
    static let priority = "If the microphone changes during a take, recording stops there. Mouthtype keeps what it recorded and asks whether to insert it."
    static let tone = "Cleanup is Off, so these options don\u{2019}t apply yet."
    static let sendAfterInsert =
        "Mouthtype sends only after it sees your text in the field or, in terminals, after the app takes the paste. If it can't tell, or you type or switch fields first, it doesn't send. It never sends in password fields."
    static let typed =
        "For apps where paste doesn't work, like some Chromium and Electron apps. Mouthtype types the text in short bursts and never uses the clipboard. Line breaks are typed as Shift+Return. Remote desktop and VM clients may need paste instead. It can't check typed text, so Send after inserting is skipped in these apps."
    static let formatted =
        "Markdown like bold, links and lists pastes as formatted text in these apps. Terminals and split pastes stay plain. Type instead of paste wins if an app is on both lists."
    static let hook = "Runs your script when a recording starts, stops and finishes. Mouthtype doesn\u{2019}t wait for it."
}

/// The words of every setting that applies right now. Rows take their title and detail from here, so search can't drift from the pages.
struct SettingsCatalog {
    private(set) var entries: [SettingEntry] = []
    private var byID: [SettingID: SettingEntry] = [:]

    init() {}

    subscript(id: SettingID) -> SettingEntry? { byID[id] }

    @MainActor init(model: SettingsModel, actions: SettingsActions) {
        for id in SettingID.all {
            guard let entry = Self.entry(id, model: model, actions: actions) else { continue }
            entries.append(entry)
            byID[id] = entry
        }
    }

    /// Entries holding every word of `query`: those whose name holds them all first, then those whose name holds some.
    func search(_ query: String) -> [SettingEntry] {
        func fold(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
                .replacingOccurrences(of: "\u{2019}", with: "'")
        }
        let words = fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        var named: [SettingEntry] = []
        var partlyNamed: [SettingEntry] = []
        var described: [SettingEntry] = []
        for entry in entries {
            let title = fold(entry.title)
            if words.allSatisfy(title.contains) {
                named.append(entry)
                continue
            }
            let all = fold([entry.title, entry.detail, entry.section, entry.page?.title ?? "", entry.keywords].joined(separator: " "))
            guard words.allSatisfy(all.contains) else { continue }
            if words.contains(where: title.contains) { partlyNamed.append(entry) } else { described.append(entry) }
        }
        return named + partlyNamed + described
    }

    @MainActor private static func entry(_ id: SettingID, model: SettingsModel, actions: SettingsActions) -> SettingEntry? {
        func make(
            _ page: SettingsModalPage?, _ section: String, _ title: String, _ detail: String = "", keywords: String = "",
            anchor: SettingID? = nil, failed: Bool = false
        ) -> SettingEntry {
            SettingEntry(
                id: id, page: page, section: section, title: title, detail: detail, keywords: keywords, anchor: anchor ?? id,
                failed: failed)
        }
        let diagnostics = actions.diagnostics
        let tone = "Tone details"
        let needsBoost = "Requires Boost saved words."
        switch id {
        case .shortcut:
            return make(
                .general, "Dictation", "Shortcut",
                model.recordingMode == .hold ? "Hold it, speak, let go." : "Press it once to start, again to stop.", keywords: "Change hotkey key")
        case .recordingBehavior:
            return make(.general, "Dictation", "Recording behavior", keywords: "Hold to talk, press to toggle")
        case .language:
            return make(.general, "Dictation", "Language", model.dictationLanguageDetail, keywords: DictationLanguageSetting.infoText)
        case .autoDetect:
            return make(
                .general, "Dictation", "Auto-detect languages", "The languages Auto-detect chooses among.",
                anchor: model.dictationLanguage == .auto ? nil : .language)
        case .matchKeyboard:
            return make(.general, "Dictation", "Match keyboard", "Use your current keyboard\u{2019}s language for each take, when Mouthtype supports it.")
        case .mouseButton:
            return make(.general, "Dictation", "Mouse button", "An extra mouse button that works like the shortcut.")
        case .triggerKey:
            return make(
                .general, "Dictation", "Pedal or key", "A key your pedal or macro key sends. It works like the shortcut.",
                keywords: "foot macro keypad F13 F14 F15 F16 F17 F18 F20")
        case .sounds:
            return make(.general, "While recording", "Recording sounds", "A small cue when you start and finish.")
        case .liveWords:
            return make(
                .general, "While recording", "Live words",
                model.usesWhisper
                    ? "Live words aren\u{2019}t available with this language setting. Only the final text is inserted."
                    : "Shows words above the pill as you speak. Only the final text is inserted.", keywords: "live preview")
        case .quietAudio:
            return make(.general, "While recording", "Quiet other audio", "Lower or mute other sound while recording, on supported devices.")
        case .microphone:
            return make(.microphone, "", "Microphone", model.microphone.status, keywords: "input", failed: model.microphone.statusFailed)
        case .inputs:
            return make(.microphone, "", "Inputs", "\(model.microphone.inputs.count) connected", keywords: "Refresh inputs microphone")
        case .bluetoothReady:
            guard model.microphone.showsReadyRow else { return nil }
            return make(
                .microphone, "", "Keep Bluetooth mic ready",
                "After a take, the next one starts sooner. macOS keeps showing the mic indicator, and headphone sound quality can drop until it ends.")
        case .microphoneTest:
            guard model.microphone.testTake != nil else { return nil }
            return make(
                .microphone, "", "Microphone test", "Say something and see what Mouthtype hears. Nothing is pasted or saved.",
                keywords: "Test microphone")
        case .microphonePriority:
            return make(
                .microphone, "", "Microphone priority list", "Rank your inputs. The first one that\u{2019}s connected wins the take.",
                keywords: "Add microphone " + SettingsFootnote.priority)
        case .priorityFallback:
            let listed = model.microphone.choice == .priorityList && model.microphone.priority != nil
            return make(
                .microphone, "", "Use System Default if no listed microphone is available", keywords: "priority fallback",
                anchor: listed ? nil : .microphonePriority)
        case .launchAtLogin:
            return make(
                .mac, "Startup", "Launch at login",
                model.loginState == .mixed ? "Waiting for approval in System Settings." : "Keep Mouthtype ready in your menu bar.")
        case .showInDock:
            return make(.mac, "Startup", "Show in Dock", "The menu bar icon stays in every mode.", keywords: "Dock icon")
        case .iCloudSync:
            guard actions.sync != nil else { return nil }
            return make(.mac, "iCloud sync", "Sync with iCloud", SyncSettings.detail)
        case .syncStatus:
            guard let sync = actions.sync else { return nil }
            return make(
                .mac, "iCloud sync", "Sync status", sync.statusText(at: Date()), keywords: "Sync now last synced",
                anchor: sync.owner.isOn ? nil : .iCloudSync, failed: sync.isFailing)
        case .deleteFromCloud:
            guard let sync = actions.sync else { return nil }
            return make(
                .mac, "iCloud sync", "Delete from iCloud",
                "Removes Mouthtype\u{2019}s data from iCloud and turns sync off on all your Macs.",
                anchor: sync.showsDelete ? nil : .iCloudSync)
        case .autoUpdates:
            guard actions.updater != nil else { return nil }
            return make(.mac, "Updates", "Check for updates automatically", "Tells you when one is ready.", keywords: "background")
        case .updates:
            guard let updater = actions.updater else { return nil }
            return make(.mac, "Updates", "Updates", updater.statusText, keywords: "Check for Updates Review Update version")
        case .achievements:
            return make(
                .mac, "Trophies", "Show trophies", "On the Stats page, worked out on this Mac. Off hides them and stops the work.",
                keywords: "achievements")
        case .microphonePermission:
            guard let diagnostics else { return nil }
            return make(
                .health, "Permissions", "Microphone", MicrophoneAccess.statusText(for: diagnostics.microphoneStatus),
                keywords: "permission Microphone Settings",
                // Not asked yet is no failure.
                failed: diagnostics.isSerious(.microphone) && diagnostics.microphoneStatus != .notDetermined)
        case .accessibilityPermission:
            guard let diagnostics else { return nil }
            return make(
                .health, "Permissions", "Accessibility", AccessibilityAccess.statusText(granted: diagnostics.accessibilityGranted, copyOnly: diagnostics.copyOnly),
                keywords: "permission Accessibility Settings", failed: diagnostics.isSerious(.accessibility))
        case .speechModel:
            guard let diagnostics else { return nil }
            return make(
                .health, "Local models", "Speech recognition", diagnostics.engineStatus, keywords: "model",
                failed: diagnostics.isSerious(.speech))
        case .cleanupModel:
            guard diagnostics != nil, let cleaner = actions.cleaner else { return nil }
            var text = cleanupStatus(cleaner)
            if model.cleanup.level.needsModel, !ready(cleaner) { text += " Dictations use Basic until the selected cleanup model is ready." }
            return make(.health, "Local models", "Cleanup", text, keywords: "model download")
        case .shortcutListener:
            guard let diagnostics else { return nil }
            return make(
                .health, "Dictation input", "Shortcut listener", diagnostics.inputDescription, keywords: "Change shortcut",
                failed: diagnostics.isSerious(.input))
        case .howDictationWorks:
            guard diagnostics != nil else { return nil }
            return make(.health, "Dictation input", "How dictation works", model.recordingInstructions)
        case .globeKey:
            guard let diagnostics, diagnostics.canRemapFn, !diagnostics.remapChecked, let globe = diagnostics.globe, globe.hasConflict else {
                return nil
            }
            return make(
                .health, "Dictation input", "Globe key",
                (globe.menuText.map { $0 + "." } ?? "Keyboard action conflicts with Fn.") + " Remap Fn, under Advanced options, hides the emoji picker instead.",
                keywords: "Keyboard Settings Fn emoji")
        case .savedSpellings:
            guard let error = diagnostics?.dictionaryError else { return nil }
            return make(.health, "Local libraries", "Saved spellings", error, keywords: "dictionary")
        case .phraseReplacements:
            guard let error = diagnostics?.phrasesError else { return nil }
            return make(.health, "Local libraries", "Phrase replacements", error, keywords: "phrases file")
        case .speed:
            guard let readout = diagnostics?.latencyReadout else { return nil }
            return make(.health, "Speed and setup", "Speed", readout, keywords: "latency")
        case .setup:
            guard diagnostics != nil else { return nil }
            return make(
                .health, "Speed and setup", "Setup", "Walk through the microphone, Accessibility and shortcut steps again.",
                keywords: "Set Up Mouthtype")
        case .status:
            guard diagnostics != nil else { return nil }
            return make(.health, "Speed and setup", "Status", keywords: "Refresh status")
        case .pauseHistory:
            return make(
                .advanced, "History and storage", "Pause history",
                "New takes keep no text or audio. Stats still count them. Stays on until you turn it off.", keywords: "history off")
        case .keepText:
            return make(
                .advanced, "History and storage", "Keep text for",
                "Older takes lose their text, search entry and word timings. Their recordings follow the audio limit below.",
                keywords: "retention " + AudioRetentionSection.footnote)
        case .keepAudio:
            return make(
                .advanced, "History and storage", AudioRetentionSection.ageTitle,
                "Failed or unfinished takes are kept for 30 days first, so you can recover them.",
                keywords: "retention recordings " + AudioRetentionSection.footnote)
        case .audioSize:
            return make(
                .advanced, "History and storage", AudioRetentionSection.sizeTitle, "Oldest recordings are removed first.",
                keywords: "storage GB " + AudioRetentionSection.footnote)
        case .importHistory:
            return make(.advanced, "History and storage", "Import history", "Bring in past takes from another app. Audio isn\u{2019}t imported.")
        case .importedHistory:
            let count = model.historyImport.importedCount
            guard count > 0 else { return nil }
            return make(
                .advanced, "History and storage", "Imported history",
                model.historyImport.writeBlockReason ?? "\(HistoryImportRows.takes(count)) from other apps.", keywords: "Remove")
        case .clearHistory:
            return make(
                .advanced, "History and storage", "Clear history",
                "Removes every take\u{2019}s text and saved audio. Your Stats, streaks and trophies stay.", keywords: "delete")
        case .boostWords:
            var text = model.boostSavedWords ? "English only." : "English only. Downloads about 100 MB the first time."
            let status = model.boostStatus.text
            if model.boostSavedWords, !status.isEmpty { text += " " + status + "." }
            return make(.advanced, "Recognition", "Boost saved words", text)
        case .learnCorrections:
            return make(.advanced, "Recognition", "Learn from my corrections", "Remembers the fixes you make by hand.")
        case .editorNames:
            return make(
                .advanced, "Recognition", "Code names from your editor",
                model.boostSavedWords ? "Favors file and function names in your editor." : needsBoost)
        case .screenNames:
            return make(.advanced, "Recognition", "Names on screen", model.boostSavedWords ? "Favors names on screen in any app." : needsBoost)
        case .fillers:
            let off = !model.cleanup.enabled && !model.appStyles.enablesCleanup
            return make(.advanced, tone, "Remove fillers", keywords: off ? SettingsFootnote.tone : "")
        case .spokenCommands:
            return make(
                .advanced, tone, "Spoken commands and lists",
                "Say \u{201C}new paragraph\u{201D}, \u{201C}number one\u{201D}, \u{201C}scratch that\u{201D}.")
        case .slashCommands:
            return make(
                .advanced, tone, "Slash commands in coding apps",
                "In terminals, editors and agent apps, \u{201C}slash research\u{201D} types /research.")
        case .spokenEmoji:
            return make(.advanced, tone, "Say an emoji by name", "English only. \u{201C}thumbs up emoji\u{201D} types \u{1F44D}.")
        case .numbers: return make(.advanced, tone, "Format numbers")
        case .lowercaseStarts: return make(.advanced, tone, "Lowercase sentence starts", "Shows as a Custom tone on the Style page.")
        case .finalStop: return make(.advanced, tone, "Drop the final period", "Shows as a Custom tone on the Style page.", keywords: "full stop")
        case .splitPastes:
            return make(
                .advanced, "Delivery", "Split long pastes in these terminals",
                "Long takes are pasted in pieces, only in the apps you turn on. Applies to every window of that app. Off by default.")
        case .terminal(let bundleID):
            guard let terminal = PasteSettings.supportedTerminals.first(where: { $0.bundleID == bundleID }) else { return nil }
            return make(.advanced, "Delivery", terminal.name, keywords: "split long pastes terminal")
        case .sendShortcut:
            return make(.advanced, "Send after inserting", "Send shortcut", "Used for automatic sends and send by voice.")
        case .sendApps:
            let none = model.sendAfterInsertBundleIDs.isEmpty
            return make(
                .advanced, "Send after inserting", "Apps", none ? "No apps send automatically after a paste." : "",
                keywords: "Add App send after inserting " + SettingsFootnote.sendAfterInsert)
        case .spokenSend:
            return make(
                .advanced, "Send by voice", "Say a phrase at the end to send",
                "Mouthtype leaves the phrase out and presses the send shortcut once your text is in the field. If it can\u{2019}t tell the text went in, it doesn\u{2019}t send. It never sends in apps on the Type instead of paste list."
            )
        case .spokenPhrases:
            return make(
                .advanced, "Send by voice", "Phrases",
                "Separate them with commas. Use words and numbers only; a phrase with anything else, or one a saved spelling already rewrites, is ignored.",
                keywords: "spoken send", anchor: model.spokenSendEnabled ? nil : .spokenSend)
        case .typedApps:
            return make(
                .advanced, "Type instead of paste", "Apps", model.typedDeliveryBundleIDs.isEmpty ? "No apps yet. Every app gets a paste." : "",
                keywords: "Add App typed key events " + SettingsFootnote.typed)
        case .formattedApps:
            return make(
                .advanced, "Paste with formatting", "Apps",
                model.formattedPasteBundleIDs.isEmpty ? "No apps yet. Every paste is plain text." : "",
                keywords: "Add App rich text " + SettingsFootnote.formatted)
        case .dictionaryFile:
            return make(
                .advanced, "Files and automation", "Dictionary file", diagnostics?.dictionaryError ?? "The saved spellings file, as plain text.",
                keywords: "Edit dictionary file spellings")
        case .remapFn:
            guard let diagnostics else { return nil }
            return make(
                .advanced, "Files and automation", "Remap Fn to hide the emoji picker",
                diagnostics.canRemapFn ? "" : "Your custom shortcut is active. Fn keeps its system behavior.", keywords: "Globe key")
        case .runScript:
            return make(
                .advanced, "Files and automation", "Run a script", model.dictationHook.scriptName ?? "No script chosen.",
                keywords: "automation hook " + SettingsFootnote.hook)
        case .includeText:
            return make(
                .advanced, "Files and automation", "Include the text",
                model.dictationHook.scriptPath == nil ? "Choose a script first." : "Sends your words to the script.", keywords: "script hook")
        case .exportSettings:
            return make(
                .advanced, "Files and automation", "Export settings file",
                model.transfer.exportMessage ?? "Settings, spellings and phrases. History and audio stay here.", keywords: "backup")
        case .importSettings:
            return make(.advanced, "Files and automation", "Import settings file", "From another Mac or a backup.", keywords: "restore")
        case .advancedOptions:
            return make(nil, "", "Advanced options", "Shows the Advanced page.")
        case .easyReader:
            return make(nil, "", "Easy Reader", "Use larger text, stronger contrast and more space in Settings.")
        }
    }

    @MainActor private static func ready(_ cleaner: any CleanupModelManaging) -> Bool { if case .ready = cleaner.state { true } else { false } }

    @MainActor private static func cleanupStatus(_ cleaner: any CleanupModelManaging) -> String {
        switch cleaner.state {
        case .absent: "\(cleaner.modelName) is not downloaded."
        case .downloading(let fraction): "\(cleaner.modelName) downloading: \(Int(min(max(fraction, 0), 1) * 100))%."
        case .loading: "\(cleaner.modelName) is loading\u{2026}"
        case .unloaded: "\(cleaner.modelName) is downloaded and loads when needed."
        case .ready: "\(cleaner.modelName) is ready."
        case .failed(let message): "\(cleaner.modelName): \(message)"
        }
    }
}
