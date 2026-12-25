import SwiftUI

/// Advanced > Automation: the script Mouthtype runs when a recording starts, stops and finishes.
struct DictationHookSection: View {
    @Bindable var model: SettingsModel

    var body: some View {
        let hook = model.dictationHook
        DesignSection(
            eyebrow: "AUTOMATION",
            footer: "Runs your script when a recording starts, stops and finishes. Mouthtype doesn\u{2019}t wait for it."
        ) {
            DesignRow(title: "Run a script", detail: hook.scriptName ?? "No script chosen.") {
                Button("Choose\u{2026}", action: model.chooseDictationScript).buttonStyle(.designSecondary).fixedSize()
                    .accessibilityLabel("Choose a script to run").accessibilityIdentifier("settings-hook-choose")
                if hook.scriptPath != nil {
                    Button("Remove", action: hook.remove).buttonStyle(.designSecondary).fixedSize()
                        .accessibilityLabel("Remove the script").accessibilityIdentifier("settings-hook-remove")
                }
            }
            if hook.cantRun { ModalCardNote(text: "Mouthtype can\u{2019}t run this file. Make it executable, or choose another.", tone: .red) }
            ModalToggleRow(
                title: "Include the text", detail: hook.scriptPath == nil ? "Choose a script first." : "Sends your words to the script.",
                isOn: Binding(get: { hook.includesText }, set: { hook.setIncludesText($0) }), identifier: "settings-hook-include-text",
                inactive: hook.scriptPath == nil
            )
            .disabled(hook.scriptPath == nil)
        }
        .onAppear { hook.recheck() }
    }
}
