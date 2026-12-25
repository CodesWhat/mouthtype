import SwiftUI

/// The card row with one switch that the Style page still draws. The Settings panel has its own `SettingsToggleRow`.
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
