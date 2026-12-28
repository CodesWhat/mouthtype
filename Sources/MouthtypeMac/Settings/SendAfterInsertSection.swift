import AppKit
import SwiftUI

/// Advanced settings for automatic and spoken sends after pasting.
struct SendAfterInsertSection: View {
    @Environment(\.designReading) private var reading
    @Bindable var model: SettingsModel
    @FocusState private var phrasesFocused: Bool

    var body: some View {
        SettingsSection(
            title: "Send after inserting",
            footer: SettingsFootnote.sendAfterInsert
        ) {
            SettingsRow(.sendShortcut) {
                SettingsPopup(
                    title: "Send shortcut",
                    selection: Binding(get: { model.sendChord }, set: { model.setSendChord($0) }),
                    choices: SendChord.allCases.map { DesignChoice($0.label, $0) }
                )
                .accessibilityIdentifier("settings-send-chord")
            }
            ForEach(model.sendAfterInsertBundleIDs, id: \.self) { bundleID in
                appRow(bundleID)
            }
            SettingsRow(.sendApps) { addButton }
            if let error = model.sendAfterInsertError { ModalCardNote(text: error, tone: DesignPalette.danger) }
        }.id(AdvancedSection.send)
        SettingsSection(title: "Send by voice") {
            SettingsToggleRow(
                .spokenSend, isOn: Binding(get: { model.spokenSendEnabled }, set: { model.setSpokenSendEnabled($0) }),
                identifier: "settings-spoken-send")
            if model.spokenSendEnabled {
                SettingsRow(.spokenPhrases) {
                    TextField("send it, send message", text: phraseBinding)
                        .textFieldStyle(.roundedBorder).controlSize(.large).frame(width: DesignReading.controlWidth).focused($phrasesFocused)
                        .onSubmit(commitPhrases).onChange(of: phrasesFocused) { _, focused in if !focused { commitPhrases() } }
                        .accessibilityLabel("Spoken send phrases").accessibilityIdentifier("settings-spoken-send-phrases")
                }
            }
        }.id(AdvancedSection.voice)
            // What was typed and not saved goes with the view, or it would keep holding imports and sync back.
            .onDisappear { model.spokenSendDraft = nil }
    }

    private var phraseBinding: Binding<String> {
        Binding(get: { model.spokenSendDraft ?? model.spokenSendPhrases.joined(separator: ", ") }, set: { model.spokenSendDraft = $0 })
    }

    private func commitPhrases() {
        guard let draft = model.spokenSendDraft else { return }
        model.setSpokenSendPhrases(draft)
        model.spokenSendDraft = nil
    }

    private var addButton: some View {
        Button("Add App…", action: model.chooseSendAfterInsertApplication).buttonStyle(.settings).fixedSize()
            .accessibilityLabel("Add an app that sends after inserting").accessibilityIdentifier("settings-send-after-insert-add")
    }

    static let unconfirmedNote = "Sends once the terminal takes the paste."

    /// The secondary line under an app that can't confirm a paste, nil for the rest.
    static func note(for bundleID: String) -> String? {
        PasteTargetPolicy.confirmsPaste(bundleID: bundleID) ? nil : unconfirmedNote
    }

    private func appRow(_ bundleID: String) -> some View {
        let name = SendAfterInsertApps.name(bundleID: bundleID)
        return HStack(spacing: 12) {
            StyleMemberIcon(member: StyleMember(kind: .app, name: name, keys: [bundleID], isBuiltIn: false))
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(DesignFont.sans(reading.body, .medium)).foregroundStyle(DesignPalette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let note = Self.note(for: bundleID) {
                    Text(note).font(DesignFont.sans(reading.caption)).foregroundStyle(reading.enlarged ? DesignPalette.ink : DesignPalette.ink3)
                        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("settings-send-after-insert-note")
                }
            }
            Spacer(minLength: 8)
            Button {
                model.removeSendAfterInsert(bundleID: bundleID)
            } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(DesignPalette.ink3)
                    .frame(width: 28, height: 28).contentShape(RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain).accessibilityLabel("Remove \(name) from Send after inserting")
            .accessibilityIdentifier("settings-send-after-insert-remove")
        }
        .padding(.vertical, 6).frame(minHeight: 48)
    }
}

/// Display names for stored bundle IDs. An app that is no longer installed falls back to its identifier.
enum SendAfterInsertApps {
    static func name(bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID), let bundle = Bundle(url: url) else { return bundleID }
        return bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url.deletingPathExtension().lastPathComponent
    }
}
