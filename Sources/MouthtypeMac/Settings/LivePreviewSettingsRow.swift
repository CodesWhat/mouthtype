import SwiftUI

struct LivePreviewSettingsRow: View {
    let model: SettingsModel

    var body: some View {
        SettingsToggleRow(
            .liveWords, isOn: Binding(get: { model.livePreview }, set: { model.setLivePreview($0) }), identifier: "settings-live-preview"
        )
        .disabled(model.usesWhisper)
    }
}
