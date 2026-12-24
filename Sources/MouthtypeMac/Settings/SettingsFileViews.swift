import AppKit
import SwiftUI

/// Settings > Advanced: save the settings to a file, or bring them in from one.
struct SettingsFileSection: View {
    let transfer: SettingsTransferModel

    var body: some View {
        DesignSection(eyebrow: "SETTINGS FILE") {
            DesignRow(
                title: "Settings file",
                detail: transfer.exportMessage ?? "Your settings, spellings and phrases in one file. History and audio stay here."
            ) {
                Button("Export\u{2026}", action: export).buttonStyle(.designSecondary).fixedSize()
                    .accessibilityLabel("Export settings").accessibilityIdentifier("settings-export")
                Button("Import\u{2026}", action: chooseFile).buttonStyle(.designSecondary).fixedSize()
                    .accessibilityLabel("Import settings").accessibilityIdentifier("settings-import")
            }
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = SettingsFile.defaultName()
        panel.message = "Saves your settings, spellings and phrases. History and audio aren't included."
        present(panel) { transfer.export(to: $0) }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose a Mouthtype settings file to preview. Nothing changes until you import."
        panel.prompt = "Preview"
        present(panel) { transfer.previewImport(fileURL: $0) }
    }

    private func present(_ panel: NSSavePanel, chosen: @escaping (URL) -> Void) {
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            chosen(url)
        }
        // The Settings modal is a sheet of its own, so the panel goes on top of it.
        var window: NSWindow? = SettingsNSWindow.existing
        while let sheet = window?.attachedSheet { window = sheet }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: handle)
        } else {
            panel.begin(completionHandler: handle)
        }
    }
}

/// The import preview: what would change, what stays, and the Import button. After an import it says what happened.
struct SettingsImportView: View {
    @Environment(\.designReading) private var reading
    let transfer: SettingsTransferModel
    static let width: CGFloat = 620

    var body: some View {
        VStack(alignment: .leading, spacing: reading.enlarged ? 18 : 14) {
            HStack(alignment: .top) {
                DesignEyebrow(transfer.fileName.isEmpty ? "Import settings" : "Import settings \u{00B7} \(transfer.fileName)")
                Spacer(minLength: 12)
                DesignCloseButton(label: transfer.result == nil ? "Close without importing" : "Close") { transfer.cancelImport() }
            }
            Text(transfer.result == nil ? "Import settings." : "Imported.")
                .font(DesignFont.serif(reading.enlarged ? 30 : 24)).foregroundStyle(DesignPalette.ink)
                .accessibilityAddTraits(.isHeader)
            if let result = transfer.result {
                done(result)
            } else {
                preview
            }
            if let message = transfer.error ?? transfer.plan?.problem { problem(message) }
            if let reason = transfer.blocked { problem(reason) }
            footer
        }
        .padding(EdgeInsets(top: 22, leading: 24, bottom: 20, trailing: 24))
        .frame(width: Self.width)
        .background(DesignPalette.bg)
    }

    @ViewBuilder private var preview: some View {
        if let notice = transfer.notice { line(notice, color: DesignPalette.orange) }
        if let plan = transfer.plan {
            if plan.isEmpty, plan.problem == nil {
                line("Nothing to change. Everything in this file that can be imported is already set.", color: DesignPalette.ink)
            }
            list {
                section("Settings that will change", plan.changes.map { ($0.label, "\($0.current) \u{2192} \($0.new)") })
                section("New spellings", plan.spellings.map { ($0.heard, "Written as \($0.written)\($0.starred ? ", starred" : "")") })
                section("New phrases", plan.phrases.map { ($0.trigger, $0.expansion) })
                section("Kept as they are", plan.kept.map { ($0.label, $0.reason) })
                section("Skipped", plan.skipped.map { ($0.label, $0.reason) })
                if plan.alreadySaved > 0 {
                    line("\(plan.alreadySaved) already saved.", color: reading.secondary)
                }
                if plan.unknown > 0 {
                    line("\(plan.unknown) unknown setting\(plan.unknown == 1 ? "" : "s") skipped. A newer Mouthtype may have made this file.", color: reading.secondary)
                }
            }
        }
    }

    @ViewBuilder private func done(_ result: SettingsImportResult) -> some View {
        line(
            "\(count(result.settings, "setting")), \(count(result.spellings, "spelling")) and \(count(result.phrases, "phrase")) imported.",
            color: DesignPalette.ink)
        if !result.notApplied.isEmpty {
            list { section("Not applied", result.notApplied.map { ($0.label, $0.reason) }) }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text(transfer.result == nil ? "Nothing changes until you import." : "")
                .font(DesignFont.sans(reading.caption)).foregroundStyle(reading.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if transfer.result == nil {
                Button("Cancel") { transfer.cancelImport() }.buttonStyle(.designSecondary).keyboardShortcut(.cancelAction).fixedSize()
                Button("Import") { transfer.confirmImport() }.buttonStyle(.designPrimary).disabled(!transfer.canImport).fixedSize()
                    .accessibilityLabel("Import settings").accessibilityIdentifier("settings-confirm-import")
            } else {
                Button("Done") { transfer.cancelImport() }.buttonStyle(.designPrimary).keyboardShortcut(.defaultAction).fixedSize()
                    .accessibilityIdentifier("settings-import-done")
            }
        }
    }

    private func list(@ViewBuilder _ content: () -> some View) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) { content() }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: reading.enlarged ? 280 : 300).fixedSize(horizontal: false, vertical: true)
    }

    /// Long sections are cut off so a full dictionary doesn't build thousands of rows.
    private static let shownRows = 100

    @ViewBuilder private func section(_ title: String, _ rows: [(String, String)]) -> some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                DesignEyebrow("\(title) \u{00B7} \(rows.count)")
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(rows.prefix(Self.shownRows).enumerated()), id: \.offset) { _, row in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.0).font(DesignFont.sans(reading.body, .medium)).foregroundStyle(DesignPalette.ink)
                            Text(row.1).font(DesignFont.sans(reading.caption)).foregroundStyle(reading.secondary).lineLimit(3)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                    }
                    if rows.count > Self.shownRows {
                        line("\u{2026} and \(rows.count - Self.shownRows) more", color: reading.secondary)
                    }
                }
                .padding(.horizontal, 4)
            }
        }
    }

    private func line(_ text: String, color: Color) -> some View {
        Text(text).font(DesignFont.sans(reading.detail)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }

    private func problem(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle").font(DesignFont.sans(reading.detail)).foregroundStyle(DesignPalette.danger)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func count(_ value: Int, _ noun: String) -> String { "\(value) \(noun)\(value == 1 ? "" : "s")" }
}
