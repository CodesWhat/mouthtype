import SwiftUI

/// A card row with one switch on the right, shared by the Settings modal pages. The switch carries the title as its accessibility label.
struct ModalToggleRow: View {
    let title: String
    var detail: String?
    @Binding var isOn: Bool
    var identifier: String?
    var inactive = false

    var body: some View {
        DesignRow(title: title, detail: detail) {
            if inactive && isOn {
                Text("Inactive").designEyebrow().fixedSize().accessibilityHidden(true)
            }
            Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.designSwitch)
                .accessibilityIdentifier(identifier ?? "")
                .accessibilityHint(inactive ? (detail ?? "") : "")
        }
    }
}

/// A line of explanation or an error inside a card, padded like a row.
struct ModalCardNote: View {
    @Environment(\.designReading) private var reading
    let text: String
    var tone: Color?

    var body: some View {
        Text(text).font(DesignFont.sans(reading.caption)).foregroundStyle(tone ?? reading.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14).padding(.vertical, 9).frame(maxWidth: .infinity, alignment: .leading)
    }
}
