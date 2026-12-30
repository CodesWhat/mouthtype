import SwiftUI
import MouthtypeCore

/// Advanced: what to do with the history already saved.
struct HistoryDataSection: View {
    let model: SettingsModel
    @State private var confirmClear = false
    static let clearTitle = "Clear all history?"
    static let clearMessage =
        "This removes the text and audio of every take, and every meeting recording with its transcript and notes, and can\u{2019}t be undone. Stats, streaks and trophies keep their totals."

    var body: some View {
        SettingsSection(title: "History and storage", footer: model.home.clearError ?? model.historyImport.removeError) {
            SettingsToggleRow(
                .pauseHistory, isOn: Binding(get: { model.historyPaused }, set: { model.setHistoryPaused($0) }),
                identifier: "settings-pause-history")
            AudioRetentionSection(model: model)
            HistoryImportRows(importer: model.historyImport)
            SettingsRow(.clearHistory) {
                Button("Clear history\u{2026}", role: .destructive) { confirmClear = true }
                    .buttonStyle(.settings).fixedSize()
                    .disabled(model.home.isClearing || model.historyImport.isWriting)
                    .accessibilityIdentifier("settings-clear-history")
            }
            ModalCardNote(text: AudioRetentionSection.footnote)
        }
        // Again after a clear, which removes imported takes too.
        .task(id: model.home.isClearing) { await model.historyImport.refreshCount() }
        .confirmationDialog(Self.clearTitle, isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear history", role: .destructive) {
                Task { await model.home.clearHistory() }
            }
        } message: {
            Text(Self.clearMessage)
        }
    }
}
