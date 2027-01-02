import AppKit
import MouthtypeCore
import SwiftUI
import UniformTypeIdentifiers

/// The History rows that bring in another app's takes and remove them again.
struct HistoryImportRows: View {
    let importer: HistoryImportModel
    @State private var confirmRemove = false

    var body: some View {
        SettingsRow(.importHistory) {
            SettingsMenu(title: "Import from\u{2026}") {
                Button("VoiceInk (CSV)\u{2026}") { chooseFile(.voiceInk) }
                Button("FluidVoice backup (JSON)\u{2026}") { chooseFile(.fluidVoice) }
                Button("TypeWhisper (JSON)\u{2026}") { chooseFile(.typeWhisper) }
            }
            .disabled(importer.historyBusyReason != nil)
            .accessibilityLabel("Import history from another app").accessibilityIdentifier("settings-import-history")
        }
        if importer.importedCount > 0 {
            SettingsRow(.importedHistory) {
                Button("Remove imported history\u{2026}", role: .destructive) { confirmRemove = true }
                    .buttonStyle(.settings).fixedSize()
                    .disabled(importer.writeBlockReason != nil)
                    .accessibilityIdentifier("settings-remove-imported")
            }
            .confirmationDialog(Self.removeTitle, isPresented: $confirmRemove, titleVisibility: .visible) {
                Button("Remove", role: .destructive) {
                    Task { await importer.removeImported() }
                }
            } message: {
                Text(Self.removeMessage(importer.importedCount))
            }
        }
    }

    static func takes(_ count: Int) -> String { "\(count.formatted()) imported take\(count == 1 ? "" : "s")" }

    static let removeTitle = "Remove imported history?"

    static func removeMessage(_ count: Int) -> String {
        "This removes \(takes(count)) and can\u{2019}t be undone. Takes you dictated in Mouthtype stay."
    }

    private func chooseFile(_ source: HistoryImportSource) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [source == .voiceInk ? .commaSeparatedText : .json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose a \(source.appName) export to preview. Nothing is imported until you confirm."
        panel.prompt = "Preview"
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            importer.preview(fileURL: url, source: source)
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

/// The history import preview: how many takes would be added, what's left out and why, and the first few takes.
struct HistoryImportView: View {
    @Environment(\.designReading) private var reading
    let importer: HistoryImportModel
    static let width: CGFloat = 560
    static let shownTakes = 3

    var body: some View {
        VStack(alignment: .leading, spacing: reading.enlarged ? 18 : 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top) {
                    Text(isDone ? "Imported" : "Import from \(importer.source.appName)")
                        .font(DesignFont.serif(reading.enlarged ? 30 : 24)).foregroundStyle(DesignPalette.ink)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 12)
                    DesignCloseButton(label: isDone ? "Close" : "Close without importing") { importer.cancel() }
                }
                if !importer.fileName.isEmpty {
                    Text(ShownText.line(importer.fileName))
                        .font(DesignFont.sans(reading.caption)).foregroundStyle(reading.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            // A short sheet takes its own height. A full one scrolls, so the buttons stay inside the window.
            HeightCap(height: reading.enlarged ? 340 : 360) {
                ScrollView {
                    VStack(alignment: .leading, spacing: reading.enlarged ? 18 : 14) { content }
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            if let message = importer.error { problem(ShownText.block(message)) }
            footer
        }
        .padding(EdgeInsets(top: 22, leading: 24, bottom: 20, trailing: 24))
        .frame(width: Self.width)
        .background(DesignPalette.bg)
    }

    private var isDone: Bool {
        if case .done = importer.phase { true } else { false }
    }

    @ViewBuilder private var content: some View {
        if case .done(let added) = importer.phase {
            line("\(count(added, "take")) imported.", color: DesignPalette.ink)
            if let already = importer.plan?.alreadyImported, already > 0 {
                line("\(already.formatted()) already imported.", color: reading.secondary)
            }
        } else if importer.phase == .reading {
            line("Reading the file\u{2026}", color: reading.secondary)
        } else if let plan = importer.plan {
            if let notice = importer.notice { line(notice, color: DesignPalette.ink) }
            preview(plan)
        }
    }

    @ViewBuilder private func preview(_ plan: HistoryImportPlan) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            line(
                plan.takes.isEmpty ? "No takes to add." : "\(count(plan.takes.count, "take")) will be added.",
                color: DesignPalette.ink)
            if let first = plan.firstDate, let last = plan.lastDate { line(Self.range(first, last), color: reading.secondary) }
            if plan.alreadyImported > 0 { line("\(plan.alreadyImported.formatted()) already imported.", color: reading.secondary) }
            line("Audio isn\u{2019}t included. Imported takes don\u{2019}t count in Stats.", color: reading.secondary)
        }
        let reasons = leftOut(plan)
        if !reasons.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Left out").font(DesignFont.sans(reading.detail, .medium)).accessibilityAddTraits(.isHeader)
                ForEach(reasons, id: \.self) { line($0, color: reading.secondary) }
            }
        }
        if !plan.takes.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("First takes").font(DesignFont.sans(reading.detail, .medium)).accessibilityAddTraits(.isHeader)
                ForEach(plan.takes.prefix(Self.shownTakes), id: \.id) { take in row(take) }
            }
        }
    }

    private func row(_ take: ImportedTake) -> some View {
        var heading = take.startedAt.formatted(date: .abbreviated, time: .shortened)
        if let app = take.appName { heading += " \u{00B7} \(ShownText.line(app))" }
        return VStack(alignment: .leading, spacing: 1) {
            Text(heading).font(DesignFont.sans(reading.caption)).foregroundStyle(reading.secondary).lineLimit(1)
            // Only the start of a very long take is laid out.
            Text(ShownText.line(String(take.text.prefix(300))))
                .font(DesignFont.sans(reading.body)).foregroundStyle(DesignPalette.ink).lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func leftOut(_ plan: HistoryImportPlan) -> [String] {
        var reasons: [String] = []
        func add(_ count: Int, _ reason: String) {
            if count > 0 { reasons.append("\(count.formatted()) \(reason)") }
        }
        add(plan.noText, "with no text")
        add(plan.badTime, "with a time that couldn\u{2019}t be used")
        add(plan.unreadable, "that couldn\u{2019}t be read")
        add(plan.tooOld, "older than your \(Self.limit(importer.textAge)) text limit")
        add(plan.tooLong, "over 100,000 characters")
        add(plan.repeated, "repeated in the file")
        return reasons
    }

    static func limit(_ age: TextRetentionAge) -> String {
        switch age {
        case .forever: ""
        case .days365: "1 year"
        case .days90: "90 day"
        case .days30: "30 day"
        case .days7: "7 day"
        case .day1: "1 day"
        }
    }

    static func range(_ first: Date, _ last: Date) -> String {
        let start = first.formatted(date: .abbreviated, time: .omitted)
        let end = last.formatted(date: .abbreviated, time: .omitted)
        return start == end ? "All from \(start)." : "From \(start) to \(end)."
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text(footnote)
                .font(DesignFont.sans(reading.caption))
                .foregroundStyle(blockedReason == nil ? reading.secondary : DesignPalette.danger)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if isDone {
                Button("Done") { importer.cancel() }.buttonStyle(.designPrimary).keyboardShortcut(.defaultAction).fixedSize()
                    .accessibilityIdentifier("history-import-done")
            } else {
                Button("Cancel") { importer.cancel() }.buttonStyle(.designSecondary).keyboardShortcut(.cancelAction).fixedSize()
                    .disabled(importer.isCancelling)
                Button("Import") { importer.confirmImport() }.buttonStyle(.designPrimary)
                    .disabled(!importer.canImport || importer.writeBlockReason != nil).fixedSize()
                    .accessibilityLabel("Import history").accessibilityIdentifier("history-confirm-import")
            }
        }
    }

    /// Why Import can't start, when the file otherwise has takes to add.
    var blockedReason: String? { importer.canImport ? importer.writeBlockReason : nil }

    var footnote: String {
        if isDone { return "" }
        if importer.isCancelling { return "Cancelling\u{2026}" }
        if importer.isImporting { return "Importing\u{2026}" }
        if let blockedReason { return blockedReason }
        return importer.canImport ? "Nothing is written until you import." : ""
    }

    private func line(_ text: String, color: Color) -> some View {
        Text(text).font(DesignFont.sans(reading.detail)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }

    private func problem(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle").font(DesignFont.sans(reading.detail)).foregroundStyle(DesignPalette.danger)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func count(_ value: Int, _ noun: String) -> String { "\(value.formatted()) \(noun)\(value == 1 ? "" : "s")" }
}
