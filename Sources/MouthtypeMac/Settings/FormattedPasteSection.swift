import SwiftUI

/// Advanced > Paste with formatting: the apps where Markdown pastes as formatted text. Empty means every app gets plain text.
struct FormattedPasteSection: View {
    @Environment(\.designReading) private var reading
    @Bindable var model: SettingsModel

    var body: some View {
        DesignSection(
            eyebrow: "PASTE WITH FORMATTING",
            footer:
                "Markdown like bold, links and lists pastes as formatted text in these apps. Terminals and split pastes stay plain. Type instead of paste wins if an app is on both lists."
        ) {
            if model.formattedPasteBundleIDs.isEmpty {
                DesignRow(title: "Off", detail: "No apps yet. Every paste is plain text.") { addButton }
            } else {
                ForEach(model.formattedPasteBundleIDs, id: \.self) { bundleID in
                    appRow(bundleID)
                }
                DesignRow(title: "Add app") { addButton }
            }
            if let error = model.formattedPasteError { ModalCardNote(text: error, tone: .red) }
        }
    }

    private var addButton: some View {
        Button("Add App…", action: model.chooseFormattedPasteApplication).buttonStyle(.designSecondary).fixedSize()
            .accessibilityLabel("Add an app that gets formatted text").accessibilityIdentifier("settings-formatted-paste-add")
    }

    private func appRow(_ bundleID: String) -> some View {
        let name = SendAfterInsertApps.name(bundleID: bundleID)
        return HStack(spacing: 12) {
            StyleMemberIcon(member: StyleMember(kind: .app, name: name, keys: [bundleID], isBuiltIn: false))
            Text(name).font(DesignFont.sans(reading.body, .medium)).foregroundStyle(DesignPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button {
                model.removeFormattedPaste(bundleID: bundleID)
            } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(DesignPalette.ink3)
                    .frame(width: 28, height: 28).contentShape(RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain).accessibilityLabel("Remove \(name) from Paste with formatting")
            .accessibilityIdentifier("settings-formatted-paste-remove")
        }
        .padding(.leading, 14).padding(.trailing, 10).padding(.vertical, 6).frame(minHeight: 40)
    }
}
