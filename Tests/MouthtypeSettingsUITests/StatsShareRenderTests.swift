import AppKit
import SwiftUI
import Testing
import MouthtypeCore
@testable import MouthtypeMac

/// Offscreen renders of the Stats footer button, its sheet and the picture. Set `MOUTHTYPE_SETTINGS_PREVIEWS` to keep the PNGs.
@MainActor @Suite(.serialized) struct StatsShareRenderTests {
    private func page(_ snapshot: StatsSnapshot) -> StatsPage {
        StatsPage(snapshot: snapshot, now: StatsPagesRenderTests.now, timeZone: StatsPagesRenderTests.zone)
    }

    /// The accessibility identifiers of everything drawn.
    private func identifiers(_ element: Any, depth: Int = 0) -> Set<String> {
        guard depth < 40, let object = element as? NSObject else { return [] }
        var found: Set<String> = []
        if object.responds(to: NSSelectorFromString("accessibilityIdentifier")),
            let id = object.value(forKey: "accessibilityIdentifier") as? String, !id.isEmpty
        {
            found.insert(id)
        }
        guard object.responds(to: NSSelectorFromString("accessibilityChildren")) else { return found }
        for child in (object.value(forKey: "accessibilityChildren") as? [Any]) ?? [] {
            found.formUnion(identifiers(child, depth: depth + 1))
        }
        return found
    }

    private func drawn(_ snapshot: StatsSnapshot) async throws -> Set<String> {
        _ = NSApplication.shared
        // SwiftUI only builds its accessibility tree for a process that says an assistive client is there.
        NSApp.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: true), with: "AXEnhancedUserInterface")
        let (view, window) = SettingsRender.host(page(snapshot).footer, dark: false, size: NSSize(width: 700, height: 200))
        defer { withExtendedLifetime(window) {} }
        try await Task.sleep(for: .milliseconds(300))
        view.layoutSubtreeIfNeeded()
        return identifiers(view)
    }

    @Test func theButtonShowsOnlyWithHistory() async throws {
        let full = try await drawn(StatsPagesRenderTests.snapshot)
        #expect(full.contains("stats-save-picture"))
        let empty = StatsSnapshot.make(samples: [], now: StatsPagesRenderTests.now, timeZone: StatsPagesRenderTests.zone)
        let none = try await drawn(empty)
        #expect(!none.contains("stats-save-picture"))
    }

    @Test func footerAndSheetRenderLightAndDark() throws {
        FontRegistry.registerBundledFonts()
        let snapshot = StatsPagesRenderTests.snapshot
        for dark in [false, true] {
            let suffix = dark ? "dark" : "light"
            let footer = try SettingsRender.render(
                page(snapshot).footer.padding(20).background(DesignPalette.panel), dark: dark, size: NSSize(width: 700, height: 110))
            try SettingsRender.save(footer, name: "stats-picture-footer-\(suffix)")
            let sheet = try SettingsRender.render(
                StatsPictureSheet(model: StatsPictureModel(content: StatsShareContent(report: snapshot.report))), dark: dark,
                size: NSSize(width: 648, height: 460))
            try SettingsRender.save(sheet, name: "stats-picture-sheet-\(suffix)")
        }
    }

    @Test func thePictureRendersItself() throws {
        let data = try #require(StatsShareCard.png(StatsShareContent(report: StatsPagesRenderTests.snapshot.report)))
        try SettingsRender.save(try #require(NSBitmapImageRep(data: data)), name: "stats-picture")
    }

    private static var longLabels: StatsShareLabels {
        var labels = StatsShareLabels()
        labels.onThisMac = "Ausschließlich auf diesem Computer berechnet"
        labels.savedCaption = "die du überhaupt nicht selbst auf der Tastatur tippen musstest"
        labels.wordsRow = "Insgesamt diktierte Wörter"
        labels.takesRow = "Abgeschlossene Aufnahmen"
        labels.streak = "Aktuelle Serie in Folge"
        labels.longestStreak = "Längste jemals erreichte Serie"
        labels.fastest = "Höchstgeschwindigkeit beim Sprechen"
        return labels
    }

    private func content(words: Int, takes: Int, streak: Int, minutes: Double) -> StatsShareContent {
        var report = StatsPagesRenderTests.snapshot.report
        report.wordsAllTime = words
        report.dictationCount = takes
        report.currentStreakDays = streak
        report.longestStreakDays = streak
        report.minutesSaved = minutes
        return StatsShareContent(report: report)
    }

    /// Far past anything a person can dictate, and then the largest the types hold.
    private var large: StatsShareContent { content(words: 123_456_789, takes: 1_234_567, streak: 36_500, minutes: 3_086_420) }
    private var largest: StatsShareContent { content(words: .max, takes: .max, streak: 1_000_000, minutes: 1e15) }

    /// Text is cut off when it can't fit its box at its smallest size, so measure each label and value that way.
    @Test func everyLabelAndValueFitsItsBox() throws {
        FontRegistry.registerBundledFonts()
        let labelType = StatsShareCard.labelType
        let valueType = StatsShareCard.valueType
        let labelFont = try #require(NSFont(name: FontRegistry.sansNames[0], size: labelType.size * labelType.shrink))
        let valueFont = try #require(NSFont(name: FontRegistry.sansNames[2], size: valueType.size * valueType.shrink))
        for labels in [StatsShareLabels(), Self.longLabels] {
            for row in largest.rows(labels) {
                let value = (row.value as NSString).size(withAttributes: [.font: valueFont])
                #expect(value.width <= StatsShareCard.valueWidth, "\(row.value)")
                let label = (row.label as NSString).boundingRect(
                    with: NSSize(width: StatsShareCard.labelWidth, height: .greatestFiniteMagnitude),
                    options: .usesLineFragmentOrigin, attributes: [.font: labelFont])
                let line = labelFont.ascender - labelFont.descender + labelFont.leading
                #expect(label.height <= line * 2 + 1, "\(row.label)")
                let longest = row.label.split(separator: " ").map { (String($0) as NSString).size(withAttributes: [.font: labelFont]).width }
                #expect((longest.max() ?? 0) <= StatsShareCard.labelWidth, "\(row.label)")
            }
        }
    }

    /// Long labels and huge numbers stay inside the margins, and each is kept to look at.
    @Test func hugeNumbersAndLongLabelsStayInsideTheMargins() throws {
        FontRegistry.registerBundledFonts()
        let cards = [
            ("stats-picture-long", StatsShareContent(report: StatsPagesRenderTests.snapshot.report), Self.longLabels),
            ("stats-picture-large", large, StatsShareLabels()),
            ("stats-picture-huge", largest, Self.longLabels),
        ]
        for (name, content, labels) in cards {
            let renderer = ImageRenderer(content: StatsShareCard(content: content, labels: labels))
            renderer.scale = StatsShareCard.scale
            let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            try SettingsRender.save(bitmap, name: name)
            var marks = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide where x < 56 || x >= bitmap.pixelsWide - 56 || y < 40 || y >= bitmap.pixelsHigh - 24 {
                    if (bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.greenComponent ?? 0) < 0.97 { marks += 1 }
                }
            }
            #expect(marks == 0, "\(name) draws into its margin")
        }
    }

    @Test func theSheetKeepsItsSize() {
        FontRegistry.registerBundledFonts()
        let model = StatsPictureModel(content: StatsShareContent(report: StatsPagesRenderTests.snapshot.report))
        let size = NSHostingView(rootView: StatsPictureSheet(model: model)).fittingSize
        #expect(size.width == 648)
        #expect((420...480).contains(size.height), "\(size)")
    }

    @Test func thePanelBelongsToThePreviewAndClosesWithIt() async {
        let model = StatsPictureModel(content: StatsShareContent(report: StatsPagesRenderTests.snapshot.report))
        var asked: NSWindow?
        var answer: ((URL?) -> Void)?
        var closed = 0
        model.render = { _ in Data() }
        model.choose = { window, reply in
            asked = window
            answer = reply
            return { closed += 1 }
        }
        let (view, window) = SettingsRender.host(StatsPictureSheet(model: model), dark: false, size: NSSize(width: 648, height: 460))
        let attached = await awaitCondition { model.window === window }
        #expect(attached)
        model.save {}
        #expect(asked === window)
        view.rootView = AnyView(EmptyView())
        let dropped = await awaitCondition { closed == 1 }
        #expect(dropped)
        answer?(URL(fileURLWithPath: "/unused"))
        #expect(model.writing == nil)
    }

    @Test func aFailedWriteShowsInTheSheet() async throws {
        FontRegistry.registerBundledFonts()
        let model = StatsPictureModel(content: StatsShareContent(report: StatsPagesRenderTests.snapshot.report))
        model.render = { _ in Data() }
        model.choose = { _, answer in
            answer(URL(fileURLWithPath: "/unused"))
            return {}
        }
        model.write = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        // Measured on the sheet by itself, which is as tall as what it shows.
        let before = NSHostingView(rootView: StatsPictureSheet(model: model)).fittingSize.height
        model.save {}
        await model.writing?.value
        #expect(model.error != nil)
        #expect(NSHostingView(rootView: StatsPictureSheet(model: model)).fittingSize.height > before)
        let bitmap = try SettingsRender.render(StatsPictureSheet(model: model), dark: false, size: NSSize(width: 648, height: 500))
        try SettingsRender.save(bitmap, name: "stats-picture-sheet-failed")
    }

    @Test func theSmallPictureRenders() throws {
        let small = content(words: 1, takes: 1, streak: 1, minutes: 0)
        let data = try #require(StatsShareCard.png(small))
        try SettingsRender.save(try #require(NSBitmapImageRep(data: data)), name: "stats-picture-small")
    }
}
