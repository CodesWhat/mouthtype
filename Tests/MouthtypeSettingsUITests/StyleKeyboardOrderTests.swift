import AppKit
import MouthtypeTestSupport
import SwiftUI
import Testing
@testable import MouthtypeCore
@testable import MouthtypeMac

/// Tab order on a Style rule row, read offscreen from the `nextKeyView` links, so it needs no key window.
@MainActor @Suite struct StyleKeyboardOrderTests {
    /// The page's width in the window at its opening size, where a rule row is one line, and at its smallest, where a row with a long
    /// name or detail puts the two buttons beside the name and the popups under it. Tab follows what is drawn either way.
    @Test(arguments: [(SettingsTheme.windowSize, false), (SettingsTheme.minimumSize, true)])
    func tabReachesARuleRowsPopupsInstructionsAndRemoveInReadingOrder(window size: NSSize, mayStack: Bool) throws {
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

        var proxies: [NSView] = []
        func collect(_ view: NSView) {
            if String(describing: type(of: view)) == "KeyViewProxy" { proxies.append(view) }
            view.subviews.forEach(collect)
        }
        collect(view)
        var stops: [NSRect] = []
        var seen = Set<ObjectIdentifier>()
        var current = proxies.first
        while let stop = current, seen.insert(ObjectIdentifier(stop)).inserted {
            if proxies.contains(where: { $0 === stop }) { stops.append(stop.convert(stop.bounds, to: nil)) }
            current = stop.nextKeyView
        }
        #expect(!window.isVisible)

        // The two rules are the last things on the page: tone, cleanup, instructions and remove for each.
        try #require(stops.count >= 8, "\(stops)")
        let rows = stride(from: stops.count - 8, to: stops.count, by: 4).map { Array(stops[$0..<$0 + 4]) }
        for row in rows {
            let stacked = row[0].width == 30
            #expect(mayStack || !stacked, "the popups come first on one line: \(row)")
            let popups = stacked ? Array(row[2...]) : Array(row[..<2])
            let buttons = stacked ? Array(row[..<2]) : Array(row[2...])
            #expect(popups.allSatisfy { $0.width > 100 }, "tone and cleanup: \(row)")
            #expect(buttons.allSatisfy { $0.width == 30 }, "Instructions and Remove: \(row)")
            #expect(popups[0].minX < popups[1].minX && buttons[0].minX < buttons[1].minX, "\(row)")
            // Window coordinates grow upward, so the line above has the larger y.
            if stacked {
                #expect(buttons[0].minY > popups[0].maxY, "buttons on the line above: \(row)")
            } else {
                #expect(popups[1].minX < buttons[0].minX && row.allSatisfy { abs($0.midY - row[0].midY) < 4 }, "one line: \(row)")
            }
        }
        #expect(rows[0][0].midY > rows[1][0].midY, "the app rule, then the website rule")
    }
}
