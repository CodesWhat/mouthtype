import SwiftUI
import MouthtypeCore

/// The Settings modal's Health page, the old Diagnostics: set up, local models, permissions, dictation input and any library problems.
/// Remap Fn and saved-audio retention moved to Advanced.
struct SettingsDiagnosticsView: View {
    @Bindable var state: SettingsDiagnostics
    @Bindable var model: SettingsModel
    let actions: SettingsActions

    var body: some View {
        Group {
            SettingsSection(title: "Permissions") {
                SettingsRow(.microphonePermission) {
                    Button("Microphone Settings…", action: actions.openMicSettings).buttonStyle(.settings).fixedSize()
                }
                SettingsRow(.accessibilityPermission) {
                    Button("Accessibility Settings…", action: actions.openAccessibilitySettings).buttonStyle(.settings).fixedSize()
                }
            }
            SettingsSection(title: "Local models") {
                SettingsRow(.speechModel) {
                    if state.engineFailed { Button("Retry model", action: actions.retrySpeech).buttonStyle(.settings).fixedSize() }
                }
                if let cleaner = actions.cleaner {
                    SettingsRow(.cleanupModel) {
                        switch cleaner.state {
                        case .absent, .failed:
                            Button("Download…") {
                                let target = cleaner.downloadTarget
                                if CleanupModelDownloadConfirmation.askToDownload(name: target.modelName, sizeMB: target.downloadSizeMB) { target.startDownload() }
                            }.buttonStyle(.settings).fixedSize()
                        case .downloading: Button("Cancel download") { cleaner.cancelDownload() }.buttonStyle(.settings).fixedSize()
                        default: EmptyView()
                        }
                    }
                }
            }
            SettingsSection(title: "Dictation input") {
                SettingsRow(.shortcutListener) {
                    Button("Change shortcut…", action: actions.changeShortcut).buttonStyle(.settings).fixedSize()
                }
                SettingsRow(.howDictationWorks) { EmptyView() }
                if state.hotkeyHealth == .secureInputOn {
                    ModalCardNote(text: "Leave the password or other secure field to use dictation. Mouthtype won\u{2019}t bypass Secure Input.")
                }
                if state.canRemapFn, state.remapConflict {
                    ModalCardNote(text: "Another app keeps changing the Fn key mapping, so Remap Fn was turned off for this session. Dictation is using the plain Fn key.")
                }
                SettingsRow(.globeKey) {
                    Button("Open Advanced") { model.revealAdvanced(.remapFn) }.buttonStyle(.settingsPair).fixedSize()
                        .accessibilityIdentifier("health-open-advanced")
                    Button("Keyboard Settings…", action: actions.openKeyboardSettings).buttonStyle(.settingsPair).fixedSize()
                }
            }
            if state.dictionaryError != nil || state.phrasesError != nil || state.historyError != nil
                || state.historyOpenFailure != nil || state.historyNotice != nil || state.historyWriteFailure
            {
                SettingsSection(title: "Local libraries") {
                    SettingsRow(.savedSpellings) {
                        Button("Edit dictionary…", action: actions.editDictionary).buttonStyle(.settings).fixedSize()
                    }
                    SettingsRow(.phraseReplacements) {
                        Button("Edit phrases file…", action: actions.editPhrasesFile).buttonStyle(.settings).fixedSize()
                    }
                    if let failure = state.historyOpenFailure {
                        ModalCardNote(
                            text: failure + ". Dictation still works, but takes aren't saved this session.",
                            tone: state.isSerious(.history) ? DesignPalette.danger : nil)
                    }
                    if state.historyWriteFailure {
                        ModalCardNote(
                            text: "History isn't saving: the last take couldn't be written. Dictation still works, but takes may be missing from history and stats.",
                            tone: state.isSerious(.history) ? DesignPalette.danger : nil)
                    }
                    if let notice = state.historyNotice { ModalCardNote(text: notice) }
                    if let error = state.historyError, state.historyOpenFailure == nil { ModalCardNote(text: "Recent takes: " + error) }
                }
            }
            SettingsSection(title: "Speed and setup") {
                SettingsRow(.speed) { EmptyView() }
                SettingsRow(.setup) {
                    Button("Set Up Mouthtype…") {
                        model.closeSettings(); actions.openSetup()
                    }
                    .buttonStyle(.settings).fixedSize().accessibilityIdentifier("settings-setup")
                }
                SettingsRow(.status) {
                    Button("Refresh status", action: actions.refreshDiagnostics).buttonStyle(.settings).fixedSize()
                }
            }
        }
    }
}
