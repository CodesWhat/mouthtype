import AppKit
import MouthtypeTestSupport
import SwiftUI
import Testing
@testable import MouthtypeCore
@testable import MouthtypeMac

/// Tab order on a Style rule row, read offscreen from the `nextKeyView` links, so it needs no key window.
@MainActor @Suite struct StyleKeyboardOrderTests {
    /// The page's width in the window at its opening size, where a rule row is one line, and at its smallest, where a row with a long
    /// name or detail puts the actions menu beside the name and the popups under it. Tab follows what is drawn either way.
    @Test(arguments: [(SettingsTheme.windowSize, false), (SettingsTheme.minimumSize, true)])
    func tabReachesARuleRowsPopupsAndActionsMenuInReadingOrder(window size: NSSize, mayStack: Bool) throws {
        _ = NSApplication.shared
        FullKeyboardAccessOverride.forced = true
        defer { FullKeyboardAccessOverride.forced = nil }
        let model = SettingsModel(defaults: TestDefaults.make("StyleKeyboardOrder"))
        model.setAppCleanupLevel(bundleID: "test.mouthtype.none", appName: "Example", level: .basic)
        model.setWebsiteCleanupLevel(domain: "rule.example.com", level: .basic)
        let (view, window) = SettingsRender.host(
            StylePage(model: model, initialTab: .context(.other)), dark: false,
            size: NSSize(width: size.width - SettingsTheme.sidebarWidth, height: 1_400))
        // SwiftUI only makes its key view proxies once AppKit works out the loop.
        window.recalculateKeyViewLoop()

        // The popups are proxies; the row's actions menu is an NSPopUpButton of its own.
        var controls: [NSView] = []
        func collect(_ view: NSView) {
            if view is NSPopUpButton || String(describing: type(of: view)) == "KeyViewProxy" { controls.append(view) }
            view.subviews.forEach(collect)
        }
        collect(view)
        var stops: [(frame: NSRect, menu: Bool)] = []
        var seen = Set<ObjectIdentifier>()
        // From the page itself, so the loop is read top to bottom wherever the subview tree puts the first control.
        var current: NSView? = view
        while let stop = current, seen.insert(ObjectIdentifier(stop)).inserted {
            if controls.contains(where: { $0 === stop }) { stops.append((stop.convert(stop.bounds, to: nil), stop is NSPopUpButton)) }
            current = stop.nextKeyView
        }
        #expect(!window.isVisible)

        // The two rules are the last things on the page: tone, cleanup and the actions menu for each.
        try #require(stops.count >= 6, "\(stops)")
        let rows = stride(from: stops.count - 6, to: stops.count, by: 3).map { Array(stops[$0..<$0 + 3]) }
        for row in rows {
            let frames = row.map(\.frame)
            let stacked = row[0].menu
            #expect(mayStack || !stacked, "the popups come first on one line: \(row)")
            #expect(row.filter(\.menu).count == 1, "one actions menu per row: \(row)")
            let popups = stacked ? Array(frames[1...]) : Array(frames[..<2])
            let menu = stacked ? frames[0] : frames[2]
            #expect(popups.allSatisfy { $0.width > 100 }, "tone and cleanup: \(row)")
            #expect((stacked ? row[0] : row[2]).menu && (24...44).contains(menu.width), "the actions menu: \(row)")
            #expect(popups[0].minX < popups[1].minX, "\(row)")
            // Window coordinates grow upward, so the line above has the larger y.
            if stacked {
                #expect(menu.minY > popups[0].maxY, "menu on the line above: \(row)")
            } else {
                #expect(popups[1].minX < menu.minX && frames.allSatisfy { abs($0.midY - frames[0].midY) < 4 }, "one line: \(row)")
            }
        }
        #expect(rows[0][0].frame.midY > rows[1][0].frame.midY, "the app rule, then the website rule")
    }
}
