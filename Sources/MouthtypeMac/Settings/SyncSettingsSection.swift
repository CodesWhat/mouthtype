import MouthtypeCore
import SwiftUI

/// Settings > Mac: keeping the libraries and settings the same through iCloud.
struct SyncSettingsSection: View {
    @Bindable var sync: SyncSettings

    var body: some View {
        let owner = sync.owner
        SettingsSection(title: "iCloud sync") {
            SettingsToggleRow(.iCloudSync, isOn: Binding(get: { owner.isOn }, set: { sync.setOn($0) }), identifier: "settings-sync")
                .disabled(sync.isBusy)
            if let note = sync.stoppedNote { ModalCardNote(text: note, tone: DesignPalette.danger) }
            if owner.isOn {
                TimelineView(.periodic(from: .now, by: 30)) { timeline in
                    let now = max(timeline.date, Date())
                    SettingsRow(.syncStatus, detail: sync.statusText(at: now), note: sync.lastSyncedText(at: now)) {
                        Button("Sync now") { owner.trigger() }.buttonStyle(.settings).fixedSize()
                            .disabled(!sync.canSyncNow).accessibilityIdentifier("settings-sync-now")
                    }
                }
                ForEach(sync.holds) { hold in held(hold) }
            }
            if sync.showsDelete {
                SettingsRow(.deleteFromCloud) {
                    Button(sync.deletion == .deleting ? "Deleting\u{2026}" : "Delete from iCloud\u{2026}", role: .destructive) {
                        sync.isConfirmingDelete = true
                    }
                    .buttonStyle(.settings).fixedSize().disabled(sync.isBusy).accessibilityIdentifier("settings-sync-delete")
                }
            }
            if let failure = sync.deletionFailure { ModalCardNote(text: failure, tone: DesignPalette.danger) }
            if sync.deletion == .deleted { ModalCardNote(text: SyncSettings.deletedNote) }
        }
        .confirmationDialog(SyncSettings.deleteTitle, isPresented: $sync.isConfirmingDelete, titleVisibility: .visible) {
            Button("Delete from iCloud", role: .destructive) { sync.delete() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(SyncSettings.deleteMessage)
        }
        .onDisappear { sync.clearResult() }
    }

    @ViewBuilder private func held(_ hold: SyncSettings.Hold) -> some View {
        if let ids = hold.ids {
            VStack(alignment: .leading, spacing: 2) {
                ModalCardNote(text: hold.text, tone: DesignPalette.ink)
                HStack(spacing: 8) {
                    Button("Delete everywhere", role: .destructive) { sync.owner.approve(ids) }
                        .accessibilityLabel("Delete \(hold.noun) everywhere")
                        .accessibilityIdentifier("settings-sync-delete-everywhere-\(hold.id)")
                    Button("Put them back") { sync.owner.putBack(hold.kind) }
                        .accessibilityLabel("Put \(hold.noun) back")
                        .accessibilityIdentifier("settings-sync-put-back-\(hold.id)")
                }
                .buttonStyle(.settingsPair).fixedSize()
                .disabled(sync.isBusy || sync.owner.isHeld || sync.owner.chosen.contains(hold.kind))
            }
            .padding(.vertical, 6)
        } else {
            ModalCardNote(text: hold.text, tone: DesignPalette.danger)
        }
    }
}
