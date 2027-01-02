import AppKit
import MouthtypeTestSupport
import SwiftUI
import Testing

@testable import MouthtypeCore
@testable import MouthtypeMac

/// The date menu, a set range, both empty states and the plain words line, on made-up takes.
/// Set MOUTHTYPE_SETTINGS_PREVIEWS to look at them.
@MainActor @Suite(.serialized) struct HomeDateRenderTests {
    private func store(_ name: String) throws -> TranscriptStore {
        let store = try TranscriptStore(url: TestScratch.folder(name).appendingPathComponent("history.sqlite"))
        let samples: [(Double, String, String)] = [
            (0, "Can you move the review to Thursday afternoon? I have the planning call until two.", "Slack"),
            (7, "The budget for the spring release is due Friday, so send me your numbers before then.", "Mail"),
            (8, "Budget review went fine. We keep the same split and look again in March.", "Notes"),
        ]
        for (days, text, app) in samples {
            let start = DictationStart(startedAt: Date().addingTimeInterval(-days * 86_400), target: DictationTarget(appName: app))
            let id = try store.begin(start)
            try store.recordInsertion(id, InsertionRecord(finalText: text))
        }
        return store
    }

    private func home(_ store: TranscriptStore, range: HistoryRange, query: String = "") async -> HomeLogModel {
        let model = HomeLogModel(store: store, observing: false)
        model.calendar = {
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = Locale(identifier: "en_US")
            calendar.firstWeekday = 1
            return calendar
        }
        model.range = range
        model.query = query
        model.searchText = query
        await model.loadText()
        return model
    }

    /// Two days in different years, the longest label the menu can show.
    private var longRange: HistoryRange {
        let calendar = Calendar(identifier: .gregorian)
        return .picked(
            calendar.date(from: DateComponents(year: 2025, month: 12, day: 28))!,
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 30))!, calendar: calendar)
    }

    /// Identifier to what VoiceOver reads, for every element of the page drawn offscreen.
    private func elements(_ element: Any, depth: Int = 0) -> [String: String] {
        guard depth < 40, let object = element as? NSObject else { return [:] }
        func string(_ name: String) -> String? {
            object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) as? String : nil
        }
        var found: [String: String] = [:]
        if let id = string("accessibilityIdentifier"), !id.isEmpty {
            found[id] = [string("accessibilityLabel"), string("accessibilityValue")].compactMap { $0 }.joined(separator: " | ")
        }
        guard object.responds(to: NSSelectorFromString("accessibilityChildren")) else { return found }
        for child in (object.value(forKey: "accessibilityChildren") as? [Any]) ?? [] {
            found.merge(elements(child, depth: depth + 1)) { first, _ in first }
        }
        return found
    }

    private func drawn(_ model: HomeLogModel, selecting: Bool = false) async throws -> [String: String] {
        _ = NSApplication.shared
        // SwiftUI only builds its accessibility tree for a process that says an assistive client is there.
        NSApp.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: true), with: "AXEnhancedUserInterface")
        var page = HomePage(model: model)
        page.startsSelecting = selecting
        let (view, window) = SettingsRender.host(HomeScreen(page: page), dark: false, size: NSSize(width: 684, height: 700))
        defer { withExtendedLifetime(window) {} }
        #expect(await awaitCondition { self.elements(view)["home-date-range"] != nil })
        #expect(!window.isVisible)
        return elements(view)
    }

    @Test func theDateControlsAndTheLineReachVoiceOver() async throws {
        let store = try store("home-date-voiceover")
        let plain = try await drawn(await home(store, range: .anyTime))
        // A menu button's name isn't in the offscreen tree (nor is Manage takes'), so only its value is read here.
        #expect(plain["home-date-range"]?.contains("Any time") == true, "\(plain)")
        #expect(plain["home-date-clear"] == nil && plain["home-plain-words"] == nil && plain["home-empty-any-time"] == nil)

        let ranged = try await drawn(await home(store, range: .lastWeek, query: "what did I say about the budget"))
        #expect(ranged["home-date-range"]?.contains("Last week") == true, "\(ranged)")
        #expect(ranged["home-date-clear"]?.contains("Show takes from any time") == true, "\(ranged)")
        #expect(ranged["home-plain-words"] != nil && ranged["home-empty-any-time"] == nil)

        let empty = try await drawn(await home(store, range: .yesterday))
        #expect(empty["home-empty-any-time"] != nil, "\(empty)")
    }

    @Test func aCheckboxOnThePageIsNamedByItsRowAndDayHeading() async throws {
        let model = await home(try store("home-date-select"), range: .anyTime)
        let take = try #require(model.takes.first)
        let shown = try await drawn(model, selecting: true)
        #expect(shown["home-select-\(take.id)"]?.contains(HomePage.selectionLabel(take)) == true, "\(shown)")
    }

    /// The date menu's items, as AppKit would show them.
    private func menu(_ model: HomeLogModel) throws -> (NSMenu, NSWindow) {
        let (view, window) = SettingsRender.host(
            Color.white.contextMenu { HomeDateMenu(model: model).actions }, dark: false, size: NSSize(width: 100, height: 100))
        let point = view.convert(NSPoint(x: 50, y: 50), to: nil)
        let event = try #require(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        var hit = view.hitTest(point)
        var menu: NSMenu?
        while menu == nil, let current = hit {
            menu = current.menu(for: event)
            hit = current.superview
        }
        return (try #require(menu), window)
    }

    @Test func theDateMenuListsEveryRange() async throws {
        let model = await home(try store("home-date-menu"), range: .lastWeek)
        let (menu, window) = try menu(model)
        defer { withExtendedLifetime(window) {} }
        let items = menu.items.filter { !$0.isSeparatorItem }
        #expect(
            items.map(\.title) == [
                "Any time", "Today", "Yesterday", "This week", "Last week", "This month", "Last month", "Choose dates\u{2026}",
            ])
        #expect(items.filter { $0.state == .on }.map(\.title) == ["Last week"])
    }

    private func datePickers(_ view: NSView) -> [NSDatePicker] {
        ((view as? NSDatePicker).map { [$0] } ?? []) + view.subviews.flatMap(datePickers)
    }

    private func key(_ characters: String, code: UInt16, in window: NSWindow) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    /// The menu's own Choose dates item, then the form it puts up: From after To, and Show. The popover itself needs a window on
    /// screen, so `SettingsKeyboardAccessTests` covers it.
    @Test(arguments: [true, false]) func chooseDatesShowsThePickedDaysAndEscapeChangesNothing(shows: Bool) async throws {
        let model = await home(try store("home-date-choose-\(shows)"), range: .lastWeek)
        // Samoa skipped 30 December 2011, which the form still has to pick and save as itself.
        model.calendar = {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "Pacific/Apia")!
            return calendar
        }
        let (menu, menuWindow) = try menu(model)
        defer { withExtendedLifetime(menuWindow) {} }
        let item = try #require(menu.items.firstIndex { $0.title == "Choose dates\u{2026}" })
        #expect(!model.choosingDates)
        menu.performActionForItem(at: item)
        #expect(await awaitCondition { model.choosingDates })

        let (view, window) = SettingsRender.host(HomeDateMenu(model: model).form, dark: false, size: NSSize(width: 230, height: 130))
        defer { withExtendedLifetime(window) {} }
        #expect(await awaitCondition { self.datePickers(view).count == 2 })
        let pickers = datePickers(view).sorted { $0.convert(NSPoint.zero, to: nil).y > $1.convert(NSPoint.zero, to: nil).y }
        for (picker, day) in zip(pickers, ["2011-12-30", "2011-12-28"]) {
            picker.dateValue = try #require(HistoryRange.date(for: day))
            #expect(picker.sendAction(picker.action, to: picker.target))
        }
        try await Task.sleep(for: .milliseconds(100))
        let press = try shows ? key("\r", code: 36, in: window) : key("\u{1B}", code: 53, in: window)
        #expect(window.performKeyEquivalent(with: press))
        #expect(await awaitCondition { !model.choosingDates })
        if shows {
            #expect(model.range == .dates(HistoryDays(first: "2011-12-28", last: "2011-12-30")))
        } else {
            #expect(model.range == .lastWeek)
        }
        #expect(!window.isVisible && !menuWindow.isVisible)
    }

    /// Takes whose text expired and whose audio is gone fill the first page, with an older one behind them.
    @Test func aPageThatDrawsNothingStillOffersOlderTakes() async throws {
        let store = try store("home-date-older")
        for n in 1...HomeLogModel.limit + 1 {
            let id = try store.begin(DictationStart(startedAt: Date().addingTimeInterval(Double(n))))
            try store.recordCapture(id, CaptureRecord(audioPath: "/tmp/gone-\(id).wav"))
            try store.recordInsertion(id, InsertionRecord(finalText: "", keepsText: false))
        }
        let model = await home(store, range: .anyTime)
        #expect(model.takes.isEmpty)
        let shown = try await drawn(model)
        #expect(shown["home-show-older"] != nil, "\(shown)")
        let bitmap = try SettingsRender.render(
            HomeScreen(page: HomePage(model: model)), dark: false, size: NSSize(width: 684, height: 320))
        try SettingsRender.save(bitmap, name: "older-only-min-light")
    }

    @Test(arguments: [false, true]) func theDateStatesRender(dark: Bool) async throws {
        FontRegistry.registerBundledFonts()
        let store = try store("home-date-render")
        let defaults = TestDefaults.make("HomeDateRender")
        let theme = dark ? "dark" : "light"
        // The narrowest window, and the narrowest one that still has the stats card, where the list is narrower yet.
        let narrow = SettingsTheme.minimumSize
        // The sidebar and the panel's margins take what the narrowest window leaves of the narrow panel's 676 pt.
        let carded = NSSize(width: narrow.width - 676 + HomeScreen.wideWidth, height: narrow.height)
        let states: [(String, HistoryRange, String)] = [
            ("menu-any-time", .anyTime, ""), ("set-range", .lastWeek, ""), ("long-range", longRange, ""),
            ("empty-range", .yesterday, ""), ("empty-search", .yesterday, "zebra"),
            ("plain-words", .lastWeek, "what did I say about the budget"),
        ]
        for (name, range, query) in states {
            for (size, label) in [(narrow, "min"), (carded, "card")] {
                let model = SettingsModel(defaults: defaults, home: await home(store, range: range, query: query))
                model.page = .home
                let bitmap = try SettingsRender.render(model: model, actions: SettingsActions(), dark: dark, size: size)
                try SettingsRender.save(bitmap, name: "\(name)-\(label)-\(theme)")
            }
        }
        for (size, label) in [(NSSize(width: 684, height: 620), "min"), (NSSize(width: HomeScreen.wideWidth, height: 620), "card")] {
            var page = HomePage(model: await home(store, range: longRange))
            page.startsSelecting = true
            let (view, window) = SettingsRender.host(HomeScreen(page: page), dark: dark, size: size)
            try await Task.sleep(for: .milliseconds(150))
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try SettingsRender.save(bitmap, name: "selecting-long-range-\(label)-\(theme)")
            withExtendedLifetime(window) {}
        }
        let form = HomeDatesForm(range: longRange, now: Date(), calendar: .current, show: { _, _ in }, cancel: {})
        try SettingsRender.save(
            try SettingsRender.render(
                form.background(DesignPalette.panel), dark: dark, size: NSSize(width: 230, height: 130)),
            name: "choose-dates-\(theme)")
    }
}
