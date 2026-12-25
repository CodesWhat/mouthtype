import SwiftUI
import MouthtypeCore

enum AdvancedSection: String, CaseIterable {
    case recognition = "Recognition"
    case tone = "Tone details"
    case delivery = "Delivery"
    case send = "Send after inserting"
    case voice = "Send by voice"
    case typed = "Type instead of paste"
    case formatted = "Paste with formatting"
    case storage = "Storage"
    case history = "History"
    case files = "Files & keys"
    case automation = "Automation"
    case settingsFile = "Settings file"
}

extension SettingsView {
    /// Settings modal, Advanced: the set-once options that used to be spread over General, Writing and Diagnostics.
    @ViewBuilder var advancedPage: some View {
        DesignSection(eyebrow: "RECOGNITION") {
            ModalToggleRow(
                title: "Boost saved words", detail: boostDetail,
                isOn: Binding(get: { model.boostSavedWords }, set: { model.setBoostSavedWords($0) }), identifier: "settings-boost-saved-words")
            ModalToggleRow(
                title: "Learn from my corrections", detail: "When you fix a take by hand, Mouthtype remembers the fix.",
                isOn: Binding(get: { model.learnCorrections }, set: { model.setLearnCorrections($0) }), identifier: "settings-learn-corrections")
            ModalToggleRow(
                title: "Code names from your editor",
                detail: model.boostSavedWords ? "Favours file and function names in your editor." : "Requires Boost saved words.",
                isOn: Binding(get: { model.editorHints }, set: { model.setEditorHints($0) }), identifier: "settings-editor-hints", inactive: !model.boostSavedWords)
            ModalToggleRow(
                title: "Names on screen",
                detail: model.boostSavedWords ? "Favours names on screen in any app." : "Requires Boost saved words.",
                isOn: Binding(get: { model.contextNames }, set: { model.setContextNames($0) }), identifier: "settings-context-names", inactive: !model.boostSavedWords)
        }.id(AdvancedSection.recognition)
        DesignSection(
            eyebrow: "TONE DETAILS",
            footer: sharedControlsEnabled
                ? nil
                : "Cleanup is Off, so these options don\u{2019}t apply yet."
        ) {
            ModalToggleRow(title: "Remove fillers", isOn: Binding(get: { model.cleanup.fillers }, set: { model.setFillers($0) }), identifier: "settings-fillers")
            ModalToggleRow(
                title: "Spoken commands and lists", detail: "Say \u{201C}new paragraph\u{201D}, \u{201C}number one\u{201D}, \u{201C}scratch that\u{201D}.",
                isOn: Binding(get: { model.cleanup.spokenCommands }, set: { model.setSpokenCommands($0) }), identifier: "settings-spoken-commands")
            ModalToggleRow(
                title: "Slash commands in coding apps", detail: "In terminals, editors and agent apps, \u{201C}slash research\u{201D} types /research.",
                isOn: Binding(get: { model.cleanup.slashCommands }, set: { model.setSlashCommands($0) }), identifier: "settings-slash-commands")
            ModalToggleRow(
                title: "Say an emoji by name", detail: "English only. \u{201C}thumbs up emoji\u{201D} types \u{1F44D}.",
                isOn: Binding(get: { model.cleanup.spokenEmoji }, set: { model.setSpokenEmoji($0) }), identifier: "settings-spoken-emoji")
            ModalToggleRow(title: "Format numbers", isOn: Binding(get: { model.cleanup.numbers }, set: { model.setNumbers($0) }), identifier: "settings-numbers")
            ModalToggleRow(
                title: "Lowercase sentence starts", detail: "Shows as a Custom tone on the Style page.",
                isOn: Binding(get: { model.cleanup.style.capitalisation == .lowercase }, set: { model.setLowercaseStarts($0) }), identifier: "settings-lowercase-starts")
            ModalToggleRow(
                title: "Drop the final full stop", detail: "Shows as a Custom tone on the Style page.",
                isOn: Binding(get: { model.cleanup.style.endingPunctuation == .dropFinalFullStop }, set: { model.setDropFinalStop($0) }), identifier: "settings-drop-final-stop")
        }.disabled(!sharedControlsEnabled).id(AdvancedSection.tone)
        DesignSection(
            eyebrow: "DELIVERY",
            footer: "Applies to every window of that terminal app. Off by default."
        ) {
            DesignRow(title: "Split long pastes in these terminals", detail: "Long takes are pasted in pieces, only in the apps you turn on.") { EmptyView() }
            ForEach(PasteSettings.supportedTerminals, id: \.bundleID) { terminal in
                ModalToggleRow(
                    title: terminal.name,
                    isOn: Binding(get: { model.chunkedTerminals.contains(terminal.bundleID) }, set: { model.setChunks($0, bundleID: terminal.bundleID) }))
            }
        }.id(AdvancedSection.delivery)
        SendAfterInsertSection(model: model)
        TypedDeliverySection(model: model).id(AdvancedSection.typed)
        FormattedPasteSection(model: model).id(AdvancedSection.formatted)
        AudioRetentionSection(model: model).id(AdvancedSection.storage)
        HistoryDataSection(model: model).id(AdvancedSection.history)
        DesignSection(eyebrow: "FILES & KEYS") {
            DesignRow(title: "Dictionary file", detail: actions.diagnostics?.dictionaryError ?? "The saved spellings file, as plain text.") {
                Button("Edit dictionary file…", action: actions.editDictionary).buttonStyle(.designSecondary).fixedSize()
                    .accessibilityIdentifier("settings-edit-dictionary")
            }
            if let state = actions.diagnostics {
                ModalToggleRow(
                    title: "Remap Fn to hide the emoji picker",
                    detail: state.canRemapFn ? nil : "Your custom shortcut is active. Fn keeps its system behavior.",
                    isOn: Binding(get: { state.remapChecked }, set: { _ in actions.toggleRemap() }), identifier: "settings-remap-fn"
                )
                .disabled(!state.canRemapFn)
            }
        }.id(AdvancedSection.files)
        DictationHookSection(model: model).id(AdvancedSection.automation)
        SettingsFileSection(transfer: model.transfer).id(AdvancedSection.settingsFile)
    }

    /// Fillers, spoken commands, numbers and tone still apply to a take a rule turns cleanup on for, so they stay
    /// editable while the global level is Off.
    private var sharedControlsEnabled: Bool { model.cleanup.enabled || model.appStyles.enablesCleanup }

    private var boostDetail: String {
        var text = model.boostSavedWords ? "English only." : "English only. Downloads about 100 MB the first time."
        let status = model.boostStatus.text
        if model.boostSavedWords, !status.isEmpty { text += " " + status + "." }
        return text
    }
}
