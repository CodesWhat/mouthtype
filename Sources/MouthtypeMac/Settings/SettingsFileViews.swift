import AppKit
import SwiftUI

/// Settings > Advanced: save the settings to a file, or bring them in from one.
struct SettingsFileSection: View {
    let transfer: SettingsTransferModel

    var body: some View {
        SettingsSection(continues: true) {
            SettingsRow(.exportSettings) {
                Button("Export\u{2026}", action: export).buttonStyle(.settings).fixedSize()
                    .accessibilityLabel("Export settings").accessibilityIdentifier("settings-export")
            }
            SettingsRow(.importSettings) {
                Button("Import\u{2026}", action: chooseFile).buttonStyle(.settings).fixedSize()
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
    /// Told which row of the list is being built. A test counts them.
    var onRowBuilt: (Int) -> Void = { _ in }
    static let width: CGFloat = 620

    var body: some View {
        VStack(alignment: .leading, spacing: reading.enlarged ? 18 : 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top) {
                    Text(transfer.result == nil ? "Import settings" : "Imported")
                        .font(DesignFont.serif(reading.enlarged ? 30 : 24)).foregroundStyle(DesignPalette.ink)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 12)
                    DesignCloseButton(label: transfer.result == nil ? "Close without importing" : "Close") { transfer.cancelImport() }
                }
                if !transfer.fileName.isEmpty {
                    Text(ShownText.line(transfer.fileName))
                        .font(DesignFont.sans(reading.caption)).foregroundStyle(reading.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            if let result = transfer.result {
                done(result)
            } else {
                preview
            }
            if let message = transfer.error ?? transfer.plan?.problem { problem(ShownText.block(message)) }
            if let reason = transfer.blocked { problem(reason) }
            footer
        }
        .padding(EdgeInsets(top: 22, leading: 24, bottom: 20, trailing: 24))
        .frame(width: Self.width)
        .background(DesignPalette.bg)
    }

    @ViewBuilder private var preview: some View {
        if let notice = transfer.notice { line(notice, color: DesignPalette.ink) }
        if let plan = transfer.plan {
            if plan.isEmpty, plan.problem == nil {
                line("Nothing to change. Everything in this file that can be imported is already set.", color: DesignPalette.ink)
            }
            list(rows(plan))
        }
    }

    @ViewBuilder private func done(_ result: SettingsImportResult) -> some View {
        line(
            "\(count(result.settings, "setting")), \(count(result.spellings, "spelling")) and \(count(result.phrases, "phrase")) imported.",
            color: DesignPalette.ink)
        list(section("Not applied", result.notApplied.map { entry($0.label, $0.reason) }))
    }

    /// One row of the list. A long list is flat, so only the rows in view are built.
    private enum Row {
        case header(String)
        case entry(String, String?)
        case detail(String)
        case note(String)
    }

    /// A row whose title and detail are one line each. Either can quote the file.
    private func entry(_ title: String, _ detail: String) -> Row { .entry(ShownText.line(title), ShownText.line(detail)) }

    private func section(_ title: String, _ rows: [Row], count: Int? = nil) -> [Row] {
        rows.isEmpty ? [] : [.header("\(title) \u{00B7} \(count ?? rows.count)")] + rows
    }

    private func rows(_ plan: SettingsImportPlan) -> [Row] {
        var changes: [Row] = []
        for change in plan.changes {
            if change.details.isEmpty {
                changes.append(entry(change.label, "\(change.current) \u{2192} \(change.new)"))
            } else {
                changes.append(.entry(change.label, nil))
                changes += change.details.map { .detail(ShownText.block($0)) }
            }
        }
        var rows = section("Settings that will change", changes, count: plan.changes.count)
        rows += section("New spellings", plan.spellings.map { entry($0.heard, "Written as \($0.written)\($0.starred ? ", favored while recognizing" : "")") })
        rows += section("New phrases", plan.phrases.map { .entry(ShownText.line($0.trigger), ShownText.block($0.expansion)) })
        rows += section("Kept as they are", plan.kept.map { entry($0.label, $0.reason) })
        rows += section("Skipped", plan.skipped.map { entry($0.label, $0.reason) })
        if plan.alreadySaved > 0 { rows.append(.note("\(plan.alreadySaved) already saved.")) }
        if plan.unknown > 0 {
            rows.append(.note("\(count(plan.unknown, "unknown setting")) skipped. A newer Mouthtype may have made this file."))
        }
        return rows
    }

    /// A few rows take their own height, up to the list's. A long list scrolls in a fixed height, which is what keeps its
    /// rows lazy: asking a scroll view how tall it would like to be builds every row.
    @ViewBuilder private func list(_ rows: [Row]) -> some View {
        let height: CGFloat = reading.enlarged ? 280 : 300
        if rows.count > 6 {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) { ForEach(rows.indices, id: \.self) { built(rows, $0) } }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: height)
        } else if !rows.isEmpty {
            HeightCap(height: height) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) { ForEach(rows.indices, id: \.self) { built(rows, $0) } }
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
    }

    private func built(_ rows: [Row], _ index: Int) -> some View {
        onRowBuilt(index)
        return view(rows[index], first: index == 0)
    }

    @ViewBuilder private func view(_ row: Row, first: Bool) -> some View {
        switch row {
        case .header(let title):
            Text(title).font(DesignFont.sans(reading.detail, .medium)).accessibilityAddTraits(.isHeader)
                .padding(.top, first ? 0 : 6)
        case .entry(let title, let detail):
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(DesignFont.sans(reading.body, .medium)).foregroundStyle(DesignPalette.ink)
                if let detail { caption(detail) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        case .detail(let text):
            caption(text)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4).frame(maxWidth: .infinity, alignment: .leading)
        case .note(let text):
            line(text, color: reading.secondary)
        }
    }

    /// Everything after a row's first line break sits indented beside a rule, so it can't pass for a row of its own.
    @ViewBuilder private func caption(_ text: String) -> some View {
        let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        VStack(alignment: .leading, spacing: 1) {
            Text(parts.first ?? "")
            if parts.count > 1 {
                Text(parts[1]).padding(.leading, 12)
                    .overlay(alignment: .leading) { Rectangle().fill(DesignPalette.ink3).frame(width: 2) }
            }
        }
        .font(DesignFont.sans(reading.caption)).foregroundStyle(reading.secondary)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text(footnote)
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

    /// Only said while there's something to import.
    var footnote: String { transfer.canImport ? "Nothing changes until you import." : "" }

    private func line(_ text: String, color: Color) -> some View {
        Text(text).font(DesignFont.sans(reading.detail)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }

    private func problem(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle").font(DesignFont.sans(reading.detail)).foregroundStyle(DesignPalette.danger)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func count(_ value: Int, _ noun: String) -> String { "\(value) \(noun)\(value == 1 ? "" : "s")" }
}

/// Its one subview at the height it asks for, or `height` if that's less.
struct HeightCap: Layout {
    let height: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) ?? .zero
        return CGSize(width: size.width, height: min(size.height, height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
