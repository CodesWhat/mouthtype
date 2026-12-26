import AppKit
import MouthtypeCore
import SwiftUI
import Testing

@testable import MouthtypeMac

@MainActor @Suite(.serialized) struct SettingsTransferRenderTests {
    @Test(arguments: [false, true]) func theSettingsFileRowRenders(enlarged: Bool) throws {
        let fixture = try SettingsTransferFixture()
        defer { fixture.tearDown() }
        FontRegistry.registerBundledFonts()
        #expect(AdvancedSection.allCases.last == .files, "the settings file rows end this section")
        for dark in [false, true] {
            let row = SettingsFileSection(transfer: fixture.model.transfer).panelRows(fixture.model)
                .environment(\.designReading, DesignReading(enlarged: enlarged))
                .padding(16).frame(width: 540).background(DesignPalette.bg)
            try render(row, width: 540, name: "settings-file-row\(enlarged ? "-easy" : "")", dark: dark)
        }
    }

    @Test(arguments: [false, true]) func theImportSheetRendersEveryState(enlarged: Bool) throws {
        let fixture = try SettingsTransferFixture()
        defer { fixture.tearDown() }
        FontRegistry.registerBundledFonts()
        try fixture.vocabulary.save(heard: "priya", written: "Priya")
        let suffix = enlarged ? "-easy" : ""
        var dictionary: [Any] = [["heard": "priya", "written": "Prya"]]
        for number in 1...30 { dictionary.append(["heard": "heard \(number)", "written": "Written\(number)"]) }
        let data = try SettingsTransferFixture.file(
            settings: ["pill.position": "top", "pill.size": "large", "app.easyReader": true, "recording.sounds": "loud", "from.later": 1],
            dictionary: dictionary, phrases: [["trigger": "sign off", "expansion": String(repeating: "Thanks and regards. ", count: 20)]])

        fixture.preview(data)
        #expect(fixture.model.transfer.canImport)
        try renderSheet(fixture, enlarged: enlarged, name: "settings-import-preview\(suffix)")

        try fixture.vocabulary.save(heard: "heard 1", written: "Mine")
        fixture.model.transfer.confirmImport()
        #expect(fixture.model.transfer.notice != nil)
        try renderSheet(fixture, enlarged: enlarged, name: "settings-import-changed\(suffix)")

        fixture.preview(try SettingsTransferFixture.file())
        #expect(!fixture.model.transfer.canImport)
        try renderSheet(fixture, enlarged: enlarged, name: "settings-import-nothing\(suffix)")

        fixture.preview(Data("nope".utf8))
        try renderSheet(fixture, enlarged: enlarged, name: "settings-import-refused\(suffix)")

        fixture.model.importBlocker = { "Finish or cancel the current dictation first." }
        fixture.preview(data)
        try renderSheet(fixture, enlarged: enlarged, name: "settings-import-busy\(suffix)")

        fixture.model.importBlocker = { nil }
        fixture.model.applyImportedSpeakers = { _ in "Finish the file transcription first." }
        fixture.preview(try SettingsTransferFixture.file(settings: ["pill.position": "top", "files.identifySpeakers": true]))
        fixture.model.transfer.confirmImport()
        #expect(fixture.model.transfer.result != nil)
        try renderSheet(fixture, enlarged: enlarged, name: "settings-import-done\(suffix)")
    }

    @Test(arguments: [false, true]) func longTextAndRulesRenderInFull(enlarged: Bool) throws {
        let fixture = try SettingsTransferFixture()
        defer { fixture.tearDown() }
        FontRegistry.registerBundledFonts()
        fixture.model.updateAppStyles { try $0.set(bundleID: "test.gone", appName: "Gone", style: nil, level: .off) }
        let instructions = String(repeating: "Write in full sentences and keep every name as I say it. ", count: 8)
        fixture.preview(
            try SettingsTransferFixture.file(
                settings: [
                    "cleanup.instructions": instructions.trimmingCharacters(in: .whitespaces),
                    "style.appRules": [
                        "apps": [["bundleID": "test.editor", "appName": "Editor", "level": "medium", "instructions": "Short sentences."]],
                        "websites": [["domain": "example.org", "level": "light"]],
                    ],
                ],
                phrases: [["trigger": "sign off", "expansion": "Thanks,\nSam\n\nSent from my desk\n1 Main Street\nAnytown"]]))
        #expect(fixture.model.transfer.canImport)
        try renderSheet(fixture, enlarged: enlarged, name: "settings-import-long\(enlarged ? "-easy" : "")")
        // The end of the list, where the phrase is.
        try renderSheet(fixture, enlarged: enlarged, name: "settings-import-long-end\(enlarged ? "-easy" : "")", atEnd: true)
    }

    /// A few rows can still be far taller than the window: the sheet's height must not depend on how little there is.
    @Test(arguments: [false, true]) func awkwardCharactersRender(enlarged: Bool) throws {
        let fixture = try SettingsTransferFixture()
        defer { fixture.tearDown() }
        FontRegistry.registerBundledFonts()
        let flag = "\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}"
        fixture.preview(
            try SettingsTransferFixture.file(
                settings: ["cleanup.instructions": "Be brief.\u{E0041} \u{202E}sdrawkcab"],
                dictionary: [["heard": "two lines", "written": "first\nsecond \u{202E}desrever"]],
                phrases: [["trigger": "sign off \u{200B}now", "expansion": "Thanks, 👩‍👩‍👧 \(flag)\nSam\n3 already saved."]]))
        try renderSheet(fixture, enlarged: enlarged, name: "settings-import-awkward\(enlarged ? "-easy" : "")")
    }

    @Test(arguments: [false, true]) func aShortListOfTallRowsStaysInsideTheWindow(enlarged: Bool) throws {
        let fixture = try SettingsTransferFixture()
        defer { fixture.tearDown() }
        FontRegistry.registerBundledFonts()
        let suffix = enlarged ? "-easy" : ""
        let tall = [
            ("newlines", "a" + String(repeating: "\n", count: 370) + "b"),
            ("wide", String(repeating: "\u{FDFD}", count: 370)),
            ("hidden", "a" + String(repeating: "\u{202E}", count: 370)),
        ]
        for (name, expansion) in tall {
            fixture.preview(try SettingsTransferFixture.file(phrases: [["trigger": "x", "expansion": expansion]]))
            #expect(fixture.model.transfer.canImport)
            try renderSheet(fixture, enlarged: enlarged, name: "settings-import-tall-\(name)\(suffix)")
        }
    }

    @Test func fiveThousandSpellingsAndPhrasesOpenAndScrollWithoutBuildingEveryRow() async throws {
        let fixture = try SettingsTransferFixture()
        defer { fixture.tearDown() }
        FontRegistry.registerBundledFonts()
        let count = SpellingCSV.maximumRows
        fixture.preview(
            try SettingsTransferFixture.file(
                dictionary: (1...count).map { ["heard": "heard \($0)", "written": "Written\($0)"] },
                phrases: (1...count).map { ["trigger": "phrase \($0)", "expansion": "Text \($0)"] }))
        let plan = try #require(fixture.model.transfer.plan)
        #expect(plan.spellings.count == count)
        #expect(plan.phrases.count == count)
        // Two headers and every spelling and phrase, none cut off.
        let last = count * 2 + 1
        var built = Set<Int>()
        let host = NSHostingView(rootView: SettingsImportView(transfer: fixture.model.transfer, onRowBuilt: { built.insert($0) }))
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        #expect(built.contains(0))
        #expect(built.count < 200, "opening built \(built.count) rows")

        let scroll = try #require(descendants(of: host).compactMap { $0 as? NSScrollView }.first)
        let reachedEnd = await awaitCondition {
            let document = scroll.documentView?.frame.height ?? 0
            scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, document - scroll.contentView.bounds.height)))
            scroll.reflectScrolledClipView(scroll.contentView)
            host.layoutSubtreeIfNeeded()
            return built.contains(last)
        }
        #expect(reachedEnd, "the last row was never built; the furthest was \(built.max() ?? -1)")
        #expect(built.count < 1_000, "opening and scrolling built \(built.count) rows")
        #expect(!window.isVisible)
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private func renderSheet(_ fixture: SettingsTransferFixture, enlarged: Bool, name: String, atEnd: Bool = false) throws {
        for dark in [false, true] {
            let sheet = SettingsImportView(transfer: fixture.model.transfer)
                .environment(\.designReading, DesignReading(enlarged: enlarged))
            try render(sheet, width: SettingsImportView.width, name: name, dark: dark, atEnd: atEnd)
        }
    }

    private func render(_ content: some View, width: CGFloat, name: String, dark: Bool, atEnd: Bool = false) throws {
        let host = NSHostingView(rootView: content.environment(\.colorScheme, dark ? .dark : .light))
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        let size = host.fittingSize
        #expect(size.width == width)
        // The Settings window can't be shorter than this, so a sheet that fits it fits the screen.
        #expect(size.height <= SettingsTheme.minimumSize.height, "\(name) is \(size.height) tall")
        host.setFrameSize(size)
        host.layoutSubtreeIfNeeded()
        if atEnd {
            let scroll = try #require(descendants(of: host).compactMap { $0 as? NSScrollView }.first)
            // A lazy list learns its height as it goes, so scroll until the end stops moving.
            for _ in 0..<5 {
                let end = max(0, (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height)
                scroll.contentView.scroll(to: NSPoint(x: 0, y: end))
                scroll.reflectScrolledClipView(scroll.contentView)
                host.layoutSubtreeIfNeeded()
            }
        }
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        #expect(bitmap.pixelsWide >= Int(size.width) && bitmap.pixelsHigh >= Int(size.height))
        #expect(!window.isVisible)
        try SettingsRender.save(bitmap, name: "\(name)-\(dark ? "dark" : "light")")
    }
}
