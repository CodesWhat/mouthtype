import SwiftUI
import MouthtypeCore

extension SettingsView {
    /// Settings modal, General: Dictation (shortcut, recording behavior, language, mouse button).
    @ViewBuilder var generalInput: some View {
        DesignSection(eyebrow: "DICTATION") {
            DesignRow(title: "Shortcut", detail: model.recordingMode == .hold ? "Hold it, speak, let go." : "Press it once to start, again to stop.") {
                DesignKbd(model.shortcut)
                Button("Change…", action: actions.changeShortcut).buttonStyle(.designSecondary).fixedSize()
                    .accessibilityLabel("Change dictation shortcut").accessibilityIdentifier("settings-shortcut")
            }
            DesignRow(title: "Recording behavior") {
                DesignPopup(
                    title: "Recording behavior",
                    selection: Binding(get: { model.recordingMode.rawValue }, set: { if let mode = RecordingMode(rawValue: $0) { model.setRecordingMode(mode) } }),
                    choices: [DesignChoice("Hold to talk", RecordingMode.hold.rawValue), DesignChoice("Press to toggle", RecordingMode.toggle.rawValue)]
                )
                .accessibilityIdentifier("settings-recording-mode")
            }
            DesignRow(
                title: "Language",
                detail: model.dictationLanguageDetail
            ) {
                Toggle("Match keyboard", isOn: Binding(get: { model.matchKeyboardLanguage }, set: { model.setMatchKeyboardLanguage($0) }))
                    .toggleStyle(.checkbox).font(DesignFont.sans(model.easyReader ? 14 : DesignFont.caption)).fixedSize()
                    .help("Use the language of your current keyboard for each take, when Mouthtype supports it.")
                    .accessibilityIdentifier("settings-match-keyboard-language")
                DesignPopup(
                    title: "Language",
                    selection: Binding(
                        get: { model.dictationLanguage.pickerValue },
                        set: { if let setting = DictationLanguageSetting(pickerValue: $0) { model.setDictationLanguage(setting) } }),
                    choices: DictationLanguageSetting.pickerChoices
                )
                .accessibilityIdentifier("settings-dictation-language")
                DesignInfoButton(title: "Language", text: DictationLanguageSetting.infoText)
                    .accessibilityIdentifier("settings-dictation-language-info")
            }
            if model.dictationLanguage == .auto {
                DesignRow(title: "Auto-detect languages", detail: "The languages Auto-detect chooses among.") {
                    Menu(model.autoDetectSummary) {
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
                    .fixedSize()
                    .accessibilityLabel("Auto-detect languages")
                    .accessibilityIdentifier("settings-auto-detect-languages")
                }
            }
            if let error = model.recordingModeError { ModalCardNote(text: error, tone: .red) }
            if let notice = model.recordingModeNotice { ModalCardNote(text: notice) }
            DesignRow(title: "Mouse button", detail: "An extra mouse button that works like the shortcut.") {
                DesignPopup(
                    title: "Mouse button",
                    selection: Binding(get: { model.mouseTrigger.rawValue }, set: { if let trigger = MouseTrigger(rawValue: $0) { model.setMouseTrigger(trigger) } }),
                    choices: MouseTrigger.allCases.map { DesignChoice($0.displayName, $0.rawValue) }
                )
                .accessibilityIdentifier("settings-mouse-trigger")
            }
            if let error = model.mouseTriggerError { ModalCardNote(text: error, tone: .red) }
            if let notice = model.mouseTriggerNotice { ModalCardNote(text: notice) }
        }
    }

    /// Settings modal, Microphone: the input picker and the priority list.
    @ViewBuilder var microphonePage: some View {
        DesignSection(eyebrow: "INPUT") {
            MicrophoneSettingsSection(model: model.microphone)
            MicrophonePriorityRows(model: model.microphone)
        }
    }

    /// Settings modal, General: While recording (sounds, live words, quiet other audio).
    @ViewBuilder var generalRecording: some View {
        DesignSection(eyebrow: "WHILE RECORDING") {
            ModalToggleRow(
                title: "Recording sounds", detail: "A small cue when you start and finish.",
                isOn: Binding(get: { model.sounds }, set: { model.setSounds($0) }), identifier: "settings-sounds")
            LivePreviewSettingsRow(model: model)
            DesignRow(title: "Quiet other audio", detail: "Lower or mute the current output while recording, on supported devices.") {
                DesignPopup(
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
        DesignSection(eyebrow: "TROPHIES") {
            ModalToggleRow(
                title: "Achievements", detail: "Trophies on the Stats page, worked out on this Mac. Off hides them and stops the work.",
                isOn: Binding(get: { model.stats.achievements.isEnabled }, set: { model.stats.setAchievementsEnabled($0) }),
                identifier: "settings-achievements")
        }
    }

    /// Settings modal, Mac: launch at login and updates.
    @ViewBuilder var generalMac: some View {
        DesignSection(eyebrow: "STARTUP") {
            DesignRow(
                title: "Launch at login",
                detail: model.loginState == .mixed ? "Waiting for approval in System Settings." : "Keep Mouthtype ready in your menu bar."
            ) {
                if model.loginState == .mixed {
                    Button("Open Login Items…") { model.toggleLogin() }.buttonStyle(.designSecondary).fixedSize()
                }
                Toggle("Launch at login", isOn: Binding(get: { model.loginState != .off }, set: { _ in model.toggleLogin() }))
                    .labelsHidden().toggleStyle(.designSwitch).accessibilityIdentifier("settings-launch-at-login")
            }
            DesignRow(title: "Show in Dock", detail: "The menu bar icon stays in every mode.") {
                DesignPopup(
                    title: "Show in Dock",
                    selection: Binding(get: { model.dockIconMode.rawValue }, set: { if let mode = DockIconMode(rawValue: $0) { model.setDockIconMode(mode) } }),
                    choices: DockIconMode.allCases.map { DesignChoice($0.label, $0.rawValue) }
                )
                .accessibilityIdentifier("settings-show-in-dock")
            }
        }
        if let updater = actions.updater {
            DesignSection(eyebrow: "UPDATES") {
                DesignRow(title: "Check for updates automatically", detail: "Mouthtype looks in the background and tells you when one is ready.") {
                    Toggle("Check for updates automatically", isOn: Binding(get: { updater.automaticallyChecksForUpdates }, set: { updater.setAutomaticChecks($0) }))
                        .labelsHidden().toggleStyle(.designSwitch).disabled(!updater.isAvailable).accessibilityIdentifier("settings-auto-updates")
                }
                DesignRow(title: "Updates", detail: updater.statusText) {
                    Button(updater.hasUpdate ? "Review Update…" : "Check for Updates…") { updater.checkForUpdates() }
                        .buttonStyle(.designSecondary).fixedSize()
                        .disabled(!updater.canCheckForUpdates).accessibilityIdentifier("settings-check-updates")
                }
            }
        }
    }
}
