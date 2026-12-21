import SwiftUI

/// Advanced > Type instead of paste: the apps that get the text as typed key events, for apps where paste fails. Empty means every app pastes.
struct TypedDeliverySection: View {
    @Environment(\.designReading) private var reading
    @Bindable var model: SettingsModel

    var body: some View {
        DesignSection(
            eyebrow: "TYPE INSTEAD OF PASTE",
            footer:
                "For apps where paste doesn't work, like some Chromium and Electron apps. Mouthtype types the text in short bursts and never uses the clipboard. Line breaks are typed as Shift+Return. Remote desktop and VM clients may need paste instead. It can't confirm typed text landed, so Press Return after inserting doesn't follow it."
        ) {
            if model.typedDeliveryBundleIDs.isEmpty {
                DesignRow(title: "Off", detail: "No apps yet. Every app gets a paste.") { addButton }
            } else {
                ForEach(model.typedDeliveryBundleIDs, id: \.self) { bundleID in
                    appRow(bundleID)
                }
                DesignRow(title: "Add app") { addButton }
            }
            if let error = model.typedDeliveryError { ModalCardNote(text: error, tone: .red) }
        }
    }

    private var addButton: some View {
        Button("Add App…", action: model.chooseTypedDeliveryApplication).buttonStyle(.designSecondary).fixedSize()
            .accessibilityLabel("Add an app that gets typed text instead of a paste").accessibilityIdentifier("settings-typed-delivery-add")
    }

    private func appRow(_ bundleID: String) -> some View {
        let name = SendAfterInsertApps.name(bundleID: bundleID)
        return HStack(spacing: 12) {
            StyleMemberIcon(member: StyleMember(kind: .app, name: name, keys: [bundleID], isBuiltIn: false))
            Text(name).font(DesignFont.sans(reading.body, .medium)).foregroundStyle(DesignPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button {
                model.removeTypedDelivery(bundleID: bundleID)
            } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(DesignPalette.ink3)
                    .frame(width: 28, height: 28).contentShape(RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain).accessibilityLabel("Remove \(name) from Type instead of paste")
            .accessibilityIdentifier("settings-typed-delivery-remove")
        }
        .padding(.leading, 14).padding(.trailing, 10).padding(.vertical, 6).frame(minHeight: 40)
    }
}
