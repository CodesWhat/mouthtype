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

    @Test func hugeNumbersAndLongLabelsRender() throws {
        FontRegistry.registerBundledFonts()
        var report = StatsPagesRenderTests.snapshot.report
        report.wordsAllTime = .max
        report.dictationCount = .max
        report.currentStreakDays = 1_000_000
        report.longestStreakDays = 1_000_000
        report.minutesSaved = 1e15
        var labels = StatsShareLabels()
        labels.onThisMac = "Ausschließlich auf diesem Computer berechnet"
        labels.savedCaption = "die du überhaupt nicht selbst auf der Tastatur tippen musstest"
        labels.wordsRow = "Insgesamt diktierte Wörter"
        labels.takesRow = "Abgeschlossene Aufnahmen"
        labels.streak = "Aktuelle Serie in Folge"
        labels.longestStreak = "Längste jemals erreichte Serie"
        labels.fastest = "Höchstgeschwindigkeit beim Sprechen"
        let card = StatsShareCard(content: StatsShareContent(report: report), labels: labels)
        try SettingsRender.save(
            try SettingsRender.render(card, dark: false, size: NSSize(width: 600, height: 315)), name: "stats-picture-long")
    }
}
