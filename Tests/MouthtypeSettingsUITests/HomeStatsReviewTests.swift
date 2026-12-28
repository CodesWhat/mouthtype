import AppKit
import MouthtypeTestSupport
import SwiftUI
import Testing
@testable import MouthtypeCore
@testable import MouthtypeMac

@MainActor private final class QuietPlayer: HistoryAudioPlaying {
    func play(_ url: URL, finished: @escaping @MainActor (Bool) -> Void) throws {}
    func stop() {}
}

/// The fixes from the first review of the redrawn Home, Stats and window. Every store and set of defaults here is temporary.
@MainActor @Suite(.serialized) struct HomeStatsReviewTests {
    private func store(_ name: String, takes: Int = 1, raw: Bool = false) throws -> (TranscriptStore, [String]) {
        let store = try TranscriptStore(url: TestScratch.folder(name).appendingPathComponent("a.sqlite"))
        var ids: [String] = []
        for index in 0..<takes {
            let id = try store.begin(DictationStart(startedAt: Date().addingTimeInterval(-Double(index) * 60), target: DictationTarget(appName: "Notes")))
            try store.recordInsertion(id, InsertionRecord(finalText: "take \(index)"))
            ids.append(id)
        }
        return (store, ids)
    }

    private func audio(_ id: String) -> RecoverableDictation {
        RecoverableDictation(
            id: id, startedAt: Date(), audioURL: URL(fileURLWithPath: "/tmp/\(id).wav"), seconds: 3, isPartial: false, isCompleted: true)
    }

    @Test func comingBackToStatsKeepsTheNewTags() async throws {
        let (store, _) = try store("review-new-tags", takes: 3)
        let stats = StatsModel(store: store, observing: false, defaults: TestDefaults.make("ReviewNewTags"))
        stats.follow(.stats)
        #expect(await awaitCondition { !stats.achievements.entries.isEmpty })
        try await Task.sleep(for: .milliseconds(200))
        // A later earn, on a shelf that has been shown: tagged NEW until it leaves the screen.
        var snapshot = try #require(stats.snapshot)
        snapshot.report.wordsAllTime = 20_000
        snapshot.report.dictationCount += 1
        let fixed = snapshot
        await stats.achievements.refresh(snapshot: fixed, now: Date(), timeZone: .current) { _ in AchievementExtras() }
        #expect(stats.achievements.hasNew)
        stats.achievements.shelfShown()
        stats.follow(.stats)  // the window becomes key again
        try await Task.sleep(for: .milliseconds(400))
        #expect(stats.achievements.hasNew, "the NEW tags stay")
    }

    @Test func theEmptyListDoesNotSayHowTheShortcutWorks() async throws {
        let empty = HomeLogModel(store: try TranscriptStore(url: TestScratch.folder("review-empty").appendingPathComponent("a.sqlite")), observing: false)
        await empty.loadText()
        #expect(empty.emptyMessage == "No takes yet. Use your shortcut and talk, and they land here.")
    }

    @Test func anOpenTypingTestSurvivesHistoryComingAndGoing() async throws {
        FontRegistry.registerBundledFonts()
        let (store, _) = try store("review-typing")
        let stats = StatsModel(store: store, observing: false, defaults: TestDefaults.make("ReviewTyping"))
        let real = stats.fetch
        let none = StatsSnapshot.make(samples: [], now: Date(), timeZone: .current)
        stats.fetch = { _, _, _ in none }
        await stats.load()
        let (view, window) = SettingsRender.host(
            ScrollView { StatsHostPage(model: stats) }, dark: false, size: NSSize(width: 800, height: 900))
        defer { withExtendedLifetime(window) {} }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(200))
            view.layoutSubtreeIfNeeded()
        }
        try await settle()
        stats.calibration.open()
        try await settle()
        #expect(stats.calibration.isOpen)
        stats.fetch = real
        await stats.load()  // history appears
        try await settle()
        #expect(stats.snapshot?.hasHistory == true && stats.calibration.isOpen, "history appearing")
        stats.fetch = { _, _, _ in none }
        await stats.load()  // cleared
        try await settle()
        #expect(stats.calibration.isOpen, "history cleared")
        stats.fetch = { _, _, _ in throw CocoaError(.fileReadUnknown) }
        await stats.load()
        try await settle()
        #expect(stats.error != nil && stats.calibration.isOpen, "a failed read")
    }

    @Test func playingDoesNotShortenARowWithALongAppName() throws {
        FontRegistry.registerBundledFonts()
        let model = HomeLogModel(observing: false)
        model.audioPlayer = QuietPlayer()
        let take = HomeTake(
            id: "row", startedAt: Date(), text: "Short.", appName: "Extraordinarily Named Application Studio Professional",
            recoverable: audio("row"))
        func height() -> CGFloat { NSHostingView(rootView: HomeTakeRow(take: take, model: model).frame(width: 700)).fittingSize.height }
        let still = height()
        model.togglePlayback(take)
        #expect(model.playingID == "row")
        #expect(height() == still)
    }

    @Test func countsOfOneAreSingular() {
        #expect(StatsHero.spoken(1, "today") == "1 word today")
        #expect(StatsHero.spoken(2, "this week") == "2 words this week")
        #expect(StatsHero.spoken(1, "take") == "1 take")
        #expect(StatsStreakColumn.barsLabel(days: 30, lit: 1, todayEmpty: false) == "30 bars, one per day; the last 1 is in the streak")
        #expect(
            StatsTapeSection.summaryLine(TodaySummary(takes: [TodayTake(startedAt: Date(), secondsIntoDay: 0, words: 1, durationMs: 1_000, appName: nil)], typingWPM: 40)).hasPrefix(
                "1 take · 1 word · "))
        #expect(TapeSlot(x: 0, count: 2, words: 1, hollow: 0, firstSeconds: 0, lastSeconds: 0, take: nil).summary.contains("· 1 word ·"))
    }

    // MARK: Every old action, on the page or in its menu

    /// The accessibility identifiers of everything the hosted page draws.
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

    private func drawn(_ page: HomePage, attach: [RecoverableDictation] = []) async throws -> Set<String> {
        _ = NSApplication.shared
        // SwiftUI only builds its accessibility tree for a process that says an assistive client is there.
        // AppKit has no current API for this application attribute, so the old setter is sent by name.
        NSApp.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: true), with: "AXEnhancedUserInterface")
        let (view, window) = SettingsRender.host(HomeScreen(page: page), dark: false, size: NSSize(width: 1100, height: 3_000))
        defer { withExtendedLifetime(window) {} }
        try await Task.sleep(for: .milliseconds(300))
        if !attach.isEmpty { page.model.attach(attach) }
        try await Task.sleep(for: .milliseconds(200))
        view.layoutSubtreeIfNeeded()
        return identifiers(view)
    }

    /// The titles of the context menu found by right-clicking down the middle of `view`.
    private func menuTitles<Content: View>(of content: Content, height: CGFloat) async throws -> Set<String> {
        let (view, window) = SettingsRender.host(content, dark: false, size: NSSize(width: 700, height: height))
        defer { withExtendedLifetime(window) {} }
        try await Task.sleep(for: .milliseconds(100))
        let point = NSPoint(x: 350, y: height / 2)
        let event = try #require(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        var hit = view.hitTest(point)
        while let current = hit {
            if let menu = current.menu(for: event) { return Set(menu.items.map(\.title)) }
            hit = current.superview
        }
        return []
    }

    @Test func everyOldHomeActionIsOnThePageOrInItsMenu() async throws {
        FontRegistry.registerBundledFonts()
        let (store, ids) = try store("review-actions", takes: HomeLogModel.limit + 5)
        let model = HomeLogModel(store: store, observing: false)
        await model.loadText()
        var page = HomePage(model: model, attention: .serious("Accessibility access needed…"), resumeHistory: {}, transcribe: {})
        let listed = try await drawn(page, attach: [audio(ids[0])])
        for id in [
            "home-transcribe", "home-search", "home-date-range", "home-manage-takes", "home-resume-history", "home-attention-fix", "home-show-older",
            "home-copy-" + ids[0], "home-play-" + ids[0], "home-recover-" + ids[0],
        ] { #expect(listed.contains(id), "not on the page: \(id)") }
        page.startsSelecting = true
        let selecting = try await drawn(page)
        for id in ["home-delete-selected", "home-select-" + ids[0]] { #expect(selecting.contains(id), "not on the page: \(id)") }

        let manage = try await menuTitles(of: Color.white.contextMenu { page.manageActions }, height: 100)
        #expect(manage.isSuperset(of: ["Select takes", "Export all history\u{2026}"]), "\(manage)")

        let take = HomeTake(
            id: "row", startedAt: Date(), text: "Cleaned.", appName: "Notes", recoverable: audio("row"), rawText: "um cleaned")
        let row = try await menuTitles(of: HomeTakeRow(take: take, model: model), height: 80)
        #expect(row.isSuperset(of: ["Copy", "Play", "Recover", "Run again…", "Copy before cleanup", "Delete this take"]), "\(row)")
    }

    // MARK: Window

    private func model() -> SettingsModel { SettingsModel(defaults: TestDefaults.make("ReviewWindow")) }

    @Test func aWindowAcrossTwoDisplaysIsNotShrunk() throws {
        let screens = [NSRect(x: 0, y: 0, width: 1920, height: 1080), NSRect(x: 1920, y: 0, width: 1280, height: 800)]
        @MainActor final class Screen { var visible = NSRect.zero }
        let screen = Screen()
        screen.visible = screens[0]
        let controller = SettingsWindow(
            model: model(), reduceTransparency: { true }, favicons: SettingsRender.favicons, visibleFrame: { _ in screen.visible },
            screenNotifications: NotificationCenter(), isDragging: { false }, screenFrames: { screens })
        let window = try #require(controller.window)
        controller.fitToScreen()
        window.setFrame(NSRect(x: 200, y: 0, width: 2600, height: 700), display: false)
        screen.visible = screens[1]  // the other display becomes the window's own
        controller.windowDidChangeScreen(Notification(name: NSWindow.didChangeScreenNotification, object: window))
        #expect(window.frame.width == 2600)
    }

    @Test func openingAndReopeningLeavesTheSidebarToggleUnfocused() async throws {
        _ = NSApplication.shared
        let controller = SettingsWindow(model: model(), reduceTransparency: { true }, favicons: SettingsRender.favicons)
        let window = try #require(controller.window as? SettingsNSWindow)
        defer { window.orderOut(nil) }
        for attempt in ["fresh", "reopened"] {
            controller.present(page: .home)
            window.contentView?.layoutSubtreeIfNeeded()
            // What AppKit does with the window's first control.
            let toggle = try #require(window.sidebarToggle)
            _ = window.makeFirstResponder(toggle)
            try await Task.sleep(for: .milliseconds(300))
            #expect(window.firstResponder !== toggle, "\(attempt): the toggle holds focus")
            window.close()
        }
    }

    @Test func theHeaderStillDragsTheWindowUnderASheet() async throws {
        _ = NSApplication.shared
        let controller = SettingsWindow(model: model(), reduceTransparency: { true }, favicons: SettingsRender.favicons)
        let window = try #require(controller.window as? SettingsNSWindow)
        var drags = 0
        window.dragHeader = { _, _ in drags += 1 }
        let strip = WindowDragView(frame: NSRect(x: 300, y: window.frame.height - 48, width: 200, height: 16))
        window.contentView?.superview?.addSubview(strip)
        let point = NSPoint(x: 400, y: strip.frame.midY)
        let press = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        // The sheet needs a window that is ordered in, not one anyone can see.
        for shown in [window, sheet] {
            shown.alphaValue = 0
            shown.ignoresMouseEvents = true
        }
        window.orderFrontRegardless()
        window.beginSheet(sheet) { _ in }
        defer {
            window.endSheet(sheet)
            window.orderOut(nil)
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(window.attachedSheet === sheet)
        window.sendEvent(press)
        #expect(drags == 1)
    }

    @Test func theSidebarToggleRingGoesRoundTheButton() {
        let button = SidebarToggleButton()
        #expect(button.focusRingMaskBounds == button.bounds)
    }

    @Test func theBundleIconIsCroppedToItsTile() throws {
        // An icon drawn as the system draws one: the tile inside a clear margin.
        let icon = NSImage(size: NSSize(width: 1024, height: 1024), flipped: false) { rect in
            NSColor.red.setFill()
            rect.insetBy(dx: 100, dy: 100).fill()
            return true
        }
        let tile = SidebarMark.tile(of: icon)
        let bitmap = try #require(tile.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        let edge = try #require(bitmap.colorAt(x: 2, y: bitmap.pixelsHigh / 2))
        #expect(edge.alphaComponent > 0.9, "the tile reaches the edge")
    }
}
