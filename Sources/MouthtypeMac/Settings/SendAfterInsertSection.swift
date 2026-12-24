import AppKit
import SwiftUI

/// Advanced settings for automatic and spoken sends after pasting.
struct SendAfterInsertSection: View {
    @Environment(\.designReading) private var reading
    @Bindable var model: SettingsModel
    @State private var phraseDraft: String?
    @FocusState private var phrasesFocused: Bool

    var body: some View {
        DesignSection(
            eyebrow: "SEND AFTER INSERTING",
            footer:
                "Mouthtype checks that the text landed before sending. In terminals, it waits for the app to read the clipboard. It never sends in password fields."
        ) {
            DesignRow(title: "Send shortcut", detail: "Used for automatic sends and send by voice.") {
                DesignPopup(
                    title: "Send shortcut",
                    selection: Binding(get: { model.sendChord }, set: { model.setSendChord($0) }),
                    choices: SendChord.allCases.map { DesignChoice($0.label, $0) }
                )
                .accessibilityIdentifier("settings-send-chord")
            }
            if model.sendAfterInsertBundleIDs.isEmpty {
                DesignRow(title: "Off", detail: "No apps send automatically after a paste.") { addButton }
            } else {
                ForEach(model.sendAfterInsertBundleIDs, id: \.self) { bundleID in
                    appRow(bundleID)
                }
                DesignRow(title: "Add app") { addButton }
            }
            if let error = model.sendAfterInsertError { ModalCardNote(text: error, tone: .red) }
        }.id(AdvancedSection.send)
        DesignSection(eyebrow: "SEND BY VOICE") {
            ModalToggleRow(
                title: "Say a phrase at the end to send",
                detail: "Mouthtype removes the phrase and uses the send shortcut once it confirms the paste, or once a terminal reads it. It doesn’t send in apps on the Type instead of paste list.",
                isOn: Binding(get: { model.spokenSendEnabled }, set: { model.setSpokenSendEnabled($0) }),
                identifier: "settings-spoken-send")
            if model.spokenSendEnabled {
                DesignRow(title: "Phrases", detail: "Separate them with commas. Use words and numbers only; a phrase with anything else, or one a saved spelling already rewrites, is ignored.") {
                    TextField("send it, send message", text: phraseBinding)
                        .textFieldStyle(.roundedBorder).frame(width: 220).focused($phrasesFocused)
                        .onSubmit(commitPhrases).onChange(of: phrasesFocused) { _, focused in if !focused { commitPhrases() } }
                        .accessibilityLabel("Spoken send phrases").accessibilityIdentifier("settings-spoken-send-phrases")
                }
            }
        }.id(AdvancedSection.voice)
    }

    private var phraseBinding: Binding<String> {
        Binding(get: { phraseDraft ?? model.spokenSendPhrases.joined(separator: ", ") }, set: { phraseDraft = $0 })
    }

    private func commitPhrases() {
        guard let draft = phraseDraft else { return }
        model.setSpokenSendPhrases(draft)
        phraseDraft = nil
    }

    private var addButton: some View {
        Button("Add App…", action: model.chooseSendAfterInsertApplication).buttonStyle(.designSecondary).fixedSize()
            .accessibilityLabel("Add an app that sends after inserting").accessibilityIdentifier("settings-send-after-insert-add")
    }

    static let unconfirmedNote = "Waits for the terminal to read the clipboard before sending."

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
        .padding(.leading, 14).padding(.trailing, 10).padding(.vertical, 6).frame(minHeight: 40)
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
