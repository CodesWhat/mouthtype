import SwiftUI
import MouthtypeCore

/// Advanced: what to do with the history already saved.
struct HistoryDataSection: View {
    let model: SettingsModel
    @State private var confirmClear = false
    static let clearTitle = "Clear all history?"
    static let clearMessage =
        "This removes the text and audio of every take and can\u{2019}t be undone. Stats, streaks and trophies keep their totals."

    var body: some View {
        DesignSection(
            eyebrow: "HISTORY",
            footer: model.home.clearError ?? model.historyImport.removeError
        ) {
            ModalToggleRow(
                title: "Pause history",
                detail: "New takes keep no text or audio. Stats still count them. Stays on until you turn it off.",
                isOn: Binding(get: { model.historyPaused }, set: { model.setHistoryPaused($0) }), identifier: "settings-pause-history")
            HistoryImportRows(importer: model.historyImport)
            DesignRow(
                title: "Clear history",
                detail: "Removes every take\u{2019}s text and saved audio. Your Stats, streaks and trophies stay."
            ) {
                Button("Clear History\u{2026}", role: .destructive) { confirmClear = true }
                    .buttonStyle(.designSecondary).fixedSize()
                    .disabled(model.home.isClearing || model.historyImport.isWriting)
                    .accessibilityIdentifier("settings-clear-history")
            }
        }
        // Again after a clear, which removes imported takes too.
        .task(id: model.home.isClearing) { await model.historyImport.refreshCount() }
        .confirmationDialog(Self.clearTitle, isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) {
                Task { await model.home.clearHistory() }
            }
        } message: {
            Text(Self.clearMessage)
        }
    }
}
