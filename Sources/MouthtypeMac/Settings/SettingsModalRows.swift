import SwiftUI

/// A line of explanation or an error between a section's rows.
struct ModalCardNote: View {
    @Environment(\.designReading) private var reading
    let text: String
    var tone: Color?

    var body: some View {
        Text(text).font(DesignFont.sans(reading.panelDetail)).foregroundStyle(tone ?? reading.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
            .containerValue(\.isSettingsNote, true)
    }
}
