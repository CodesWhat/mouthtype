import SwiftUI
import MouthtypeCore

extension SettingsView {
    /// Settings modal, General: Dictation (shortcut, recording behavior, language, mouse button).
    @ViewBuilder var generalInput: some View {
        SettingsSection(title: "Dictation") {
            SettingsRow(.shortcut, key: model.shortcut) {
                Button("Change\u{2026}", action: actions.changeShortcut).buttonStyle(.settings).fixedSize()
                    .accessibilityLabel("Change dictation shortcut").accessibilityIdentifier("settings-shortcut")
            }
            SettingsRow(.recordingBehavior) {
                SettingsPopup(
                    title: "Recording behavior",
                    selection: Binding(get: { model.recordingMode.rawValue }, set: { if let mode = RecordingMode(rawValue: $0) { model.setRecordingMode(mode) } }),
                    choices: [DesignChoice("Hold to talk", RecordingMode.hold.rawValue), DesignChoice("Press to toggle", RecordingMode.toggle.rawValue)]
                )
                .accessibilityIdentifier("settings-recording-mode")
            }
            if let error = model.recordingModeError { ModalCardNote(text: error, tone: DesignPalette.danger) }
            if let notice = model.recordingModeNotice { ModalCardNote(text: notice) }
            SettingsRow(.language, info: DictationLanguageSetting.infoText, infoIdentifier: "settings-dictation-language-info") {
                SettingsPopup(
                    title: "Language",
                    selection: Binding(
                        get: { model.dictationLanguage.pickerValue },
                        set: { if let setting = DictationLanguageSetting(pickerValue: $0) { model.setDictationLanguage(setting) } }),
                    choices: DictationLanguageSetting.pickerChoices
                )
                .accessibilityIdentifier("settings-dictation-language")
            }
            if model.dictationLanguage == .auto {
                SettingsRow(.autoDetect) {
                    SettingsMenu(title: model.autoDetectSummary) {
                        ForEach(DictationLanguage.allCases.sorted { $0.englishName < $1.englishName }, id: \.self) { language in
                            Toggle(
                                language.englishName,
                                isOn: Binding(
                                    get: { model.autoDetectLanguages.contains(language) },
                                    set: { on in
                                        var list = model.autoDetectLanguages.filter { $0 != language }
                                        if on { list.append(language) }
                                        model.setAutoDetectLanguages(list)
                                    })
                            )
                            .disabled(model.autoDetectLanguages == [language])
                        }
                    }
                    .accessibilityLabel("Auto-detect languages")
                    .accessibilityIdentifier("settings-auto-detect-languages")
                }
            }
            SettingsToggleRow(
                .matchKeyboard,
                isOn: Binding(get: { model.matchKeyboardLanguage }, set: { model.setMatchKeyboardLanguage($0) }),
                identifier: "settings-match-keyboard-language")
            SettingsRow(.mouseButton) {
                SettingsPopup(
                    title: "Mouse button",
                    selection: Binding(get: { model.mouseTrigger.rawValue }, set: { if let trigger = MouseTrigger(rawValue: $0) { model.setMouseTrigger(trigger) } }),
                    choices: MouseTrigger.allCases.map { DesignChoice($0.displayName, $0.rawValue) }
                )
                .accessibilityIdentifier("settings-mouse-trigger")
            }
            if let error = model.mouseTriggerError { ModalCardNote(text: error, tone: DesignPalette.danger) }
            if let notice = model.mouseTriggerNotice { ModalCardNote(text: notice) }
            SettingsRow(.triggerKey) {
                SettingsPopup(
                    title: "Pedal or key",
                    selection: Binding(get: { model.triggerKey.rawValue }, set: { if let key = TriggerKey(rawValue: $0) { model.setTriggerKey(key) } }),
                    choices: TriggerKey.allCases.map { DesignChoice($0.displayName, $0.rawValue) }
                )
                .accessibilityIdentifier("settings-trigger-key")
            }
            if let error = model.triggerKeyError { ModalCardNote(text: error, tone: DesignPalette.danger) }
        }
    }

    /// Settings modal, Microphone: the input picker and the priority list.
    @ViewBuilder var microphonePage: some View {
        SettingsSection {
            MicrophoneSettingsSection(model: model.microphone)
            MicrophonePriorityRows(model: model.microphone)
        }
    }

    /// Settings modal, General: While recording (sounds, live words, quiet other audio).
    @ViewBuilder var generalRecording: some View {
        SettingsSection(title: "While recording") {
            SettingsToggleRow(.sounds, isOn: Binding(get: { model.sounds }, set: { model.setSounds($0) }), identifier: "settings-sounds")
            LivePreviewSettingsRow(model: model)
            SettingsRow(.quietAudio) {
                SettingsPopup(
                    title: "Quiet other audio",
                    selection: Binding(get: { model.quietAudioMode.rawValue }, set: { if let mode = QuietAudioMode(rawValue: $0) { model.setQuietAudioMode(mode) } }),
                    choices: QuietAudioMode.allCases.map { DesignChoice($0.label, $0.rawValue) }
                )
                .accessibilityIdentifier("settings-quiet-audio")
            }
        }
    }

    /// Settings modal, Mac: the trophy shelf on Stats.
    @ViewBuilder var generalTrophies: some View {
        SettingsSection(title: "Trophies") {
            SettingsToggleRow(
                .achievements,
                isOn: Binding(get: { model.stats.achievements.isEnabled }, set: { model.stats.setAchievementsEnabled($0) }),
                identifier: "settings-achievements")
        }
    }

    /// Settings modal, Mac: launch at login, iCloud sync and updates.
    @ViewBuilder var generalMac: some View {
        SettingsSection(title: "Startup") {
            SettingsRow(.launchAtLogin) {
                if model.loginState == .mixed {
                    Button("Open Login Items\u{2026}") { model.toggleLogin() }.buttonStyle(.settings).fixedSize()
                }
                Toggle("Launch at login", isOn: Binding(get: { model.loginState != .off }, set: { _ in model.toggleLogin() }))
                    .labelsHidden().toggleStyle(.designSwitch).accessibilityIdentifier("settings-launch-at-login")
            }
            SettingsRow(.showInDock) {
                SettingsPopup(
                    title: "Show in Dock",
                    selection: Binding(get: { model.dockIconMode.rawValue }, set: { if let mode = DockIconMode(rawValue: $0) { model.setDockIconMode(mode) } }),
                    choices: DockIconMode.allCases.map { DesignChoice($0.label, $0.rawValue) }
                )
                .accessibilityIdentifier("settings-show-in-dock")
            }
        }
        if let sync = actions.sync { SyncSettingsSection(sync: sync) }
        if let updater = actions.updater {
            SettingsSection(title: "Updates") {
                SettingsRow(.autoUpdates) {
                    Toggle("Check for updates automatically", isOn: Binding(get: { updater.automaticallyChecksForUpdates }, set: { updater.setAutomaticChecks($0) }))
                        .labelsHidden().toggleStyle(.designSwitch).disabled(!updater.isAvailable).accessibilityIdentifier("settings-auto-updates")
                }
                SettingsRow(.updates) {
                    Button(updater.hasUpdate ? "Review update…" : "Check for updates…") { updater.checkForUpdates() }
                        .buttonStyle(.settings).fixedSize()
                        .disabled(!updater.canCheckForUpdates).accessibilityIdentifier("settings-check-updates")
                }
            }
        }
    }
}
