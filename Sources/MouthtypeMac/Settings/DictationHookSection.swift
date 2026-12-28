import SwiftUI

/// Advanced > Automation: the script Mouthtype runs when a recording starts, stops and finishes.
struct DictationHookSection: View {
    @Bindable var model: SettingsModel

    var body: some View {
        let hook = model.dictationHook
        SettingsSection(
            footer: SettingsFootnote.hook, continues: true
        ) {
            SettingsRow(.runScript) {
                Button("Choose\u{2026}", action: model.chooseDictationScript)
                    .buttonStyle(SettingsButtonStyle(paired: hook.scriptPath != nil)).fixedSize()
                    .accessibilityLabel("Choose a script to run").accessibilityIdentifier("settings-hook-choose")
                if hook.scriptPath != nil {
                    Button("Remove", action: hook.remove).buttonStyle(.settingsPair).fixedSize()
                        .accessibilityLabel("Remove the script").accessibilityIdentifier("settings-hook-remove")
                }
            }
            if hook.cantRun { ModalCardNote(text: "Mouthtype can\u{2019}t run this file. Make it executable, or choose another.", tone: DesignPalette.danger) }
            SettingsToggleRow(
                .includeText, isOn: Binding(get: { hook.includesText }, set: { hook.setIncludesText($0) }),
                identifier: "settings-hook-include-text", inactive: hook.scriptPath == nil
            )
            .disabled(hook.scriptPath == nil)
        }
        .onAppear { hook.recheck() }
    }
}
