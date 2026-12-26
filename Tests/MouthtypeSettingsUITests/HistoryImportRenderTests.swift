import AppKit
import MouthtypeCore
import SwiftUI
import Testing

@testable import MouthtypeMac

@MainActor @Suite(.serialized) struct HistoryImportRenderTests {
    @Test(arguments: [false, true]) func theHistorySectionRendersWithAndWithoutImportedTakes(enlarged: Bool) async throws {
        let fixture = try HistoryImportFixture()
        defer { fixture.tearDown() }
        FontRegistry.registerBundledFonts()
        let suffix = enlarged ? "-easy" : ""
        func renderSection(_ name: String) throws {
            for dark in [false, true] {
                let section = HistoryDataSection(model: fixture.settings.model).panelRows(fixture.settings.model)
                    .environment(\.designReading, DesignReading(enlarged: enlarged))
                    .padding(16).frame(width: 540).background(DesignPalette.bg)
                // A panel section scrolls, so only the sheets have to fit the window.
                try render(section, width: 540, name: name + suffix, dark: dark, mustFit: false)
            }
        }
        try renderSection("history-section-none")
        await fixture.preview(try fixture.file((1...12).map { ("take \($0)", "2026-10-0\(1 + $0 % 9)T10:00:00Z") }))
        await fixture.confirm()
        #expect(fixture.model.importedCount == 12)
        try renderSection("history-section-imported")
        fixture.model.blocker = { "Finish or cancel the current dictation first." }
        try renderSection("history-section-blocked")
    }

    @Test(arguments: [false, true]) func theImportSheetRendersEveryState(enlarged: Bool) async throws {
        let fixture = try HistoryImportFixture()
        defer { fixture.tearDown() }
        FontRegistry.registerBundledFonts()
        let suffix = enlarged ? "-easy" : ""
        func renderSheet(_ name: String) throws {
            for dark in [false, true] {
                let sheet = HistoryImportView(importer: fixture.model).environment(\.designReading, DesignReading(enlarged: enlarged))
                try render(sheet, width: HistoryImportView.width, name: name + suffix, dark: dark)
            }
        }
        let long = String(repeating: "A long invented take about the garden and the weather. ", count: 12)
        let url = try fixture.file([
            ("\"\(long)\"", "2026-10-09T10:00:00Z"), ("Book the table for seven", "2026-09-12T18:30:00Z"),
            ("Send the draft to Priya", "2026-08-01T08:00:00Z"), ("another one", "2026-07-01T08:00:00Z"),
        ])
        fixture.model.preview(fileURL: url, source: .voiceInk)
        try renderSheet("history-import-reading")
        await fixture.model.task?.value
        try renderSheet("history-import-preview")
        fixture.model.blocker = { "Finish or cancel the current dictation first." }
        try renderSheet("history-import-blocked")
        fixture.model.blocker = { nil }

        // Every reason a row can be left out, at once.
        fixture.settings.model.setTextRetention(.days90)
        await fixture.preview(try fixture.file([("saved", "2026-10-01T10:00:00Z")], name: "first.csv"))
        await fixture.confirm()
        let tooLong = String(repeating: "a", count: HistoryImport.maximumCharacters + 1)
        await fixture.preview(
            try fixture.file([
                ("saved", "2026-10-01T10:00:00Z"), ("\"\(long)\"", "2026-10-09T10:00:00Z"), ("kept two", "2026-09-09T10:00:00Z"),
                ("kept two", "2026-09-09T10:00:00Z"), ("", "2026-10-02T10:00:00Z"), ("bad time", "soon"),
                ("too,many", "2026-10-02T10:00:00Z"), ("old", "2025-01-01T10:00:00Z"), (tooLong, "2026-10-02T10:00:00Z"),
            ]))
        try renderSheet("history-import-left-out")
        await fixture.confirm()
        try renderSheet("history-import-done")

        // The tallest the sheet gets: three long takes, every reason, and the notice that the list changed.
        var rows = [
            ("saved", "2026-10-01T10:00:00Z"), ("", "2026-10-02T10:00:00Z"), ("bad time", "soon"), ("too,many", "2026-10-02T10:00:00Z"),
            ("old", "2025-01-01T10:00:00Z"), (tooLong, "2026-10-02T10:00:00Z"),
        ]
        for day in 3...6 { rows.append(("\"\(day) \(long)\"", "2026-10-0\(day)T10:00:00Z")) }
        rows.append(rows[rows.count - 1])
        await fixture.preview(try fixture.file(rows))
        let first = try #require(fixture.model.plan?.takes.first)
        try fixture.store.importHistory([first], source: .voiceInk)
        await fixture.confirm()
        #expect(fixture.model.notice != nil && fixture.model.phase == .preview)
        try renderSheet("history-import-tallest")

        await fixture.preview(url, source: .fluidVoice)
        try renderSheet("history-import-refused")
    }

    @Test func anImportedTakeSaysWhereItCameFromOnHome() throws {
        FontRegistry.registerBundledFonts()
        let take = HomeTake(
            id: "imported", startedAt: HistoryImportFixture.now, text: "Book the table for seven on Friday.", appName: "Notes",
            importedFrom: "voiceink")
        for dark in [false, true] {
            let row = HomeTakeRow(take: take, model: HomeLogModel(observing: false))
                .padding(16).frame(width: 540).background(DesignPalette.bg)
            try render(row, width: 540, name: "history-import-home-row", dark: dark)
        }
    }

    /// A confirmation dialog is a system alert that can't be drawn offscreen, so an alert with the same words stands in.
    @Test func theConfirmationsRead() throws {
        let alerts = [
            ("history-remove-imported-confirm", HistoryImportRows.removeTitle, HistoryImportRows.removeMessage(1_204), "Remove"),
            ("history-clear-confirm", HistoryDataSection.clearTitle, HistoryDataSection.clearMessage, "Clear History"),
        ]
        for (name, title, message, action) in alerts {
            for dark in [false, true] {
                let alert = NSAlert()
                alert.messageText = title
                alert.informativeText = message
                alert.addButton(withTitle: action).hasDestructiveAction = true
                alert.addButton(withTitle: "Cancel")
                alert.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                alert.layout()
                let view = try #require(alert.window.contentView)
                let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                #expect(!alert.window.isVisible)
                // The alert's own background is a window material that doesn't draw offscreen.
                let card = SwiftUI.Image(nsImage: NSImage(cgImage: try #require(bitmap.cgImage), size: view.bounds.size))
                    .background(DesignPalette.bg)
                try render(card, width: view.bounds.width, name: name, dark: dark)
            }
        }
    }

    private func render(_ content: some View, width: CGFloat, name: String, dark: Bool, mustFit: Bool = true) throws {
        let host = NSHostingView(rootView: content.environment(\.colorScheme, dark ? .dark : .light))
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        let size = host.fittingSize
        #expect(size.width == width)
        if mustFit { #expect(size.height <= SettingsTheme.minimumSize.height, "\(name) is \(size.height) tall") }
        host.setFrameSize(size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        #expect(!window.isVisible)
        try SettingsRender.save(bitmap, name: "\(name)-\(dark ? "dark" : "light")")
    }
}
