import SwiftUI
import MouthtypeCore

enum AdvancedSection: String, CaseIterable {
    case history = "History and storage"
    case recognition = "Recognition"
    case tone = "Tone details"
    case delivery = "Delivery"
    case send = "Send after inserting"
    case voice = "Send by voice"
    case typed = "Type instead of paste"
    case formatted = "Paste with formatting"
    case files = "Files and automation"
    case automation = "Automation"
    case settingsFile = "Settings file"
}

extension SettingsView {
    /// Settings modal, Advanced: the set-once options that used to be spread over General, Writing and Diagnostics.
    @ViewBuilder var advancedPage: some View {
        HistoryDataSection(model: model).id(AdvancedSection.history)
        SettingsSection(title: "Recognition") {
            SettingsToggleRow(
                .boostWords, isOn: Binding(get: { model.boostSavedWords }, set: { model.setBoostSavedWords($0) }),
                identifier: "settings-boost-saved-words")
            SettingsToggleRow(
                .learnCorrections, isOn: Binding(get: { model.learnCorrections }, set: { model.setLearnCorrections($0) }),
                identifier: "settings-learn-corrections")
            SettingsToggleRow(
                .editorNames, isOn: Binding(get: { model.editorHints }, set: { model.setEditorHints($0) }),
                identifier: "settings-editor-hints", inactive: !model.boostSavedWords)
            SettingsToggleRow(
                .screenNames, isOn: Binding(get: { model.contextNames }, set: { model.setContextNames($0) }),
                identifier: "settings-context-names", inactive: !model.boostSavedWords)
        }.id(AdvancedSection.recognition)
        SettingsSection(
            title: "Tone details",
            footer: sharedControlsEnabled
                ? nil
                : "Cleanup is Off, so these options don\u{2019}t apply yet."
        ) {
            SettingsToggleRow(.fillers, isOn: Binding(get: { model.cleanup.fillers }, set: { model.setFillers($0) }), identifier: "settings-fillers")
            SettingsToggleRow(
                .spokenCommands, isOn: Binding(get: { model.cleanup.spokenCommands }, set: { model.setSpokenCommands($0) }),
                identifier: "settings-spoken-commands")
            SettingsToggleRow(
                .slashCommands, isOn: Binding(get: { model.cleanup.slashCommands }, set: { model.setSlashCommands($0) }),
                identifier: "settings-slash-commands")
            SettingsToggleRow(
                .spokenEmoji, isOn: Binding(get: { model.cleanup.spokenEmoji }, set: { model.setSpokenEmoji($0) }),
                identifier: "settings-spoken-emoji")
            SettingsToggleRow(.numbers, isOn: Binding(get: { model.cleanup.numbers }, set: { model.setNumbers($0) }), identifier: "settings-numbers")
            SettingsToggleRow(
                .lowercaseStarts,
                isOn: Binding(get: { model.cleanup.style.capitalisation == .lowercase }, set: { model.setLowercaseStarts($0) }),
                identifier: "settings-lowercase-starts")
            SettingsToggleRow(
                .finalStop,
                isOn: Binding(get: { model.cleanup.style.endingPunctuation == .dropFinalFullStop }, set: { model.setDropFinalStop($0) }),
                identifier: "settings-drop-final-stop")
        }.disabled(!sharedControlsEnabled).id(AdvancedSection.tone)
        SettingsSection(title: "Delivery") {
            SettingsRow(.splitPastes) { EmptyView() }
            ForEach(PasteSettings.supportedTerminals, id: \.bundleID) { terminal in
                SettingsToggleRow(
                    .terminal(terminal.bundleID),
                    isOn: Binding(get: { model.chunkedTerminals.contains(terminal.bundleID) }, set: { model.setChunks($0, bundleID: terminal.bundleID) }))
            }
        }.id(AdvancedSection.delivery)
        SendAfterInsertSection(model: model)
        TypedDeliverySection(model: model).id(AdvancedSection.typed)
        FormattedPasteSection(model: model).id(AdvancedSection.formatted)
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection(title: "Files and automation") {
                SettingsRow(.dictionaryFile) {
                    Button("Edit dictionary file…", action: actions.editDictionary).buttonStyle(.settings).fixedSize()
                        .accessibilityIdentifier("settings-edit-dictionary")
                }
                if let state = actions.diagnostics {
                    SettingsToggleRow(
                        .remapFn, isOn: Binding(get: { state.remapChecked }, set: { _ in actions.toggleRemap() }), identifier: "settings-remap-fn"
                    )
                    .disabled(!state.canRemapFn)
                }
            }.id(AdvancedSection.files)
            DictationHookSection(model: model).id(AdvancedSection.automation)
            SettingsFileSection(transfer: model.transfer).id(AdvancedSection.settingsFile)
        }
    }

    /// Fillers, spoken commands, numbers and tone still apply to a take a rule turns cleanup on for, so they stay
    /// editable while the global level is Off.
    private var sharedControlsEnabled: Bool { model.cleanup.enabled || model.appStyles.enablesCleanup }
}
