import AppKit
import MouthtypeTestSupport
import SwiftUI
import Testing
@testable import MouthtypeCore
@testable import MouthtypeMac

@MainActor private final class SilentPlayer: HistoryAudioPlaying {
    func play(_ url: URL, finished: @escaping @MainActor (Bool) -> Void) throws {}
    func stop() {}
}

/// The rules of the redrawn Home and Stats pages: nothing moves on hover or focus, nothing is dropped, and Home shows the same
/// numbers as Stats. Every store and set of defaults here is temporary.
@MainActor @Suite(.serialized) struct HomeStatsRedesignTests {
    private let rowWidth: CGFloat = 700

    private func take(text: String? = "Remember to send Priya the updated agenda before the end of the day, and loop in Hove.") -> HomeTake {
        HomeTake(
            id: "row", startedAt: Date(), text: text, appName: "Mail",
            recoverable: RecoverableDictation(
                id: "row", startedAt: Date(), audioURL: URL(fileURLWithPath: "/tmp/row.wav"), seconds: 10, isPartial: false,
                isCompleted: true))
    }

    /// Hosts one row and returns where its transcript sits, the row's height and a bitmap.
    private func layout(_ row: HomeTakeRow) throws -> (text: CGRect, height: CGFloat, bitmap: NSBitmapImageRep) {
        final class Box { var frame = CGRect.null }
        let box = Box()
        var row = row
        row.textFrame = { box.frame = $0 }
        let height = NSHostingView(rootView: row.frame(width: rowWidth)).fittingSize.height
        let view = row.frame(width: rowWidth).frame(maxHeight: .infinity, alignment: .top).background(DesignPalette.panel)
        let bitmap = try SettingsRender.render(view, dark: false, size: NSSize(width: rowWidth, height: 90))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        return (box.frame, height, bitmap)
    }

    /// Whether anything is drawn in the column of the row `fromRight` points in from the right edge.
    private func draws(_ bitmap: NSBitmapImageRep, fromRight: ClosedRange<CGFloat>) -> Bool {
        let scale = CGFloat(bitmap.pixelsWide) / rowWidth
        let top = Int(12 * scale), bottom = Int(40 * scale)
        var shades: Set<Int> = []
        for x in Int((rowWidth - fromRight.upperBound) * scale)..<Int((rowWidth - fromRight.lowerBound) * scale) {
            for y in top..<bottom {
                guard let colour = bitmap.colorAt(x: x, y: y) else { continue }
                shades.insert(Int((colour.redComponent * 40).rounded()))
            }
        }
        return shades.count > 1
    }

    // The trailing padding is 10 and Copy is 30 wide; Recover and Play sit to its left.
    private let copyColumn: ClosedRange<CGFloat> = 12...38
    private let playAndRecover: ClosedRange<CGFloat> = 44...180

    @Test func transcriptNeverMovesAndCopyAlwaysShows() throws {
        FontRegistry.registerBundledFonts()
        let model = HomeLogModel(observing: false)
        var idle = HomeTakeRow(take: take(), model: model)
        idle.forcedHover = false
        var hovered = idle
        hovered.forcedHover = true
        var focused = idle
        focused.forcedFocus = .play

        let atRest = try layout(idle), underPointer = try layout(hovered), withFocus = try layout(focused)
        #expect(!atRest.text.isNull && atRest.text.width > 300)
        #expect(underPointer.text == atRest.text && withFocus.text == atRest.text)
        #expect(underPointer.height == atRest.height && withFocus.height == atRest.height)

        for shown in [atRest, underPointer, withFocus] { #expect(draws(shown.bitmap, fromRight: copyColumn), "Copy is always drawn") }
        #expect(!draws(atRest.bitmap, fromRight: playAndRecover), "Play and Recover wait for hover or focus")
        #expect(draws(underPointer.bitmap, fromRight: playAndRecover))
        #expect(draws(withFocus.bitmap, fromRight: playAndRecover))
    }

    @Test func recoverStaysShownWhenThereIsNoTranscriptAndPlayingKeepsStopShown() throws {
        FontRegistry.registerBundledFonts()
        let model = HomeLogModel(observing: false)
        model.audioPlayer = SilentPlayer()
        var lost = HomeTakeRow(take: take(text: nil), model: model)
        lost.forcedHover = false
        #expect(draws(try layout(lost).bitmap, fromRight: playAndRecover))
        #expect(HomeTakeRow.revealsActions(hovering: false, focused: nil, playing: true))
        #expect(HomeTakeRow.revealsActions(hovering: false, focused: .recover, playing: false))
        #expect(!HomeTakeRow.revealsActions(hovering: false, focused: nil, playing: false))
    }

    @Test func everyOldHomeActionIsStillInTheSources() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/MouthtypeMac/Settings/HomePage.swift"), encoding: .utf8)
        for text in [
            "home-transcribe", "home-search", "home-manage-takes", "home-select-takes", "home-export", "home-delete-selected", "home-select-",
            "home-show-older", "home-resume-history", "home-attention-fix", "home-copy-", "home-play-", "home-recover-", "home-rerun-",
            "home-delete-", "home-imported-", "Copy before cleanup", "Run again…", "Delete this take",
        ] { #expect(source.contains(text), "missing \(text)") }
        let model = HomeLogModel(observing: false)
        var plain = take()
        plain.recoverable = nil
        #expect(HomeTakeRow(take: take(), model: model).canRerun)
        #expect(!HomeTakeRow(take: plain, model: model).canRerun)
        plain.rerunText = "Another result"
        #expect(HomeTakeRow(take: plain, model: model).canRerun, "an earlier run can still be compared without audio")
    }

    @Test func homeHeadingNamesTheShortcutAndHowItWorks() {
        #expect(HomeTitle().spoken == "Hold Fn and speak")
        #expect(HomeTitle(shortcut: "Right ⌥", toggles: false).spoken == "Hold Right ⌥ and speak")
        #expect(HomeTitle(shortcut: "Caps Lock", toggles: true).spoken == "Press Caps Lock and speak")
        #expect(HomeTitle(shortcut: "").spoken == "Dictate from anywhere")
    }

    private func seeded(_ count: Int, at url: URL, now: Date) throws -> TranscriptStore {
        let store = try TranscriptStore(url: url)
        for index in 0..<count {
            let started = now.addingTimeInterval(-Double(index) * 60)
            let id = try store.begin(DictationStart(startedAt: started, target: DictationTarget(appName: "Notes")))
            try store.recordCapture(id, CaptureRecord(audioMs: 9_000, voicedMs: 8_000))
            try store.recordInsertion(id, InsertionRecord(finalText: "take number \(index) with a few more words in it"))
        }
        return store
    }

    @Test func homeNumbersAreTheStatsNumbersAndNothingShowsWithoutData() async throws {
        let directory = TestScratch.folder("home-stats-numbers")
        let defaults = TestDefaults.make("HomeStatsNumbers")
        let stats = StatsModel(
            store: try seeded(40, at: directory.appendingPathComponent("a.sqlite"), now: Date()), observing: false, defaults: defaults)
        #expect(HomeStats(snapshot: stats.snapshot) == nil, "nothing is shown while the numbers are loading")
        await stats.load()
        let report = try #require(stats.snapshot).report
        let numbers = try #require(HomeStats(snapshot: stats.snapshot))
        var expected = [StatsFormat.number(report.wordsThisWeek)]
        if report.wordsToday > 0 { expected.append(StatsFormat.number(report.wordsToday)) }
        expected.append(StatsFormat.number(report.currentStreakDays))
        #expect(numbers.figures.map(\.value) == expected)
        #expect(numbers.saved == (report.minutesSaved.rounded() >= 1 ? StatsFormat.savedHeadline(minutes: report.minutesSaved) : nil))

        var quiet = try #require(stats.snapshot)
        quiet.report.wordsToday = 0
        quiet.report.wordsThisWeek = 0
        quiet.report.currentStreakDays = 0
        quiet.report.minutesSaved = 12
        let old = try #require(HomeStats(snapshot: quiet))
        #expect(old.figures.isEmpty && old.line == nil && old.saved == "12 minutes you didn’t have to type.")
        quiet.report.minutesSaved = 0
        #expect(HomeStats(snapshot: quiet) == nil)

        let none = StatsModel(
            store: try TranscriptStore(url: directory.appendingPathComponent("empty.sqlite")), observing: false, defaults: defaults)
        await none.load()
        let empty = try #require(HomeStats(snapshot: none.snapshot))
        #expect(empty.isEmpty && empty.figures.isEmpty && empty.saved == nil && empty.line == nil)
    }

    @Test func homeFollowsTheStoreAndHoldsTrophiesUntilStatsIsSeen() async throws {
        let directory = TestScratch.folder("home-stats-follow")
        let defaults = TestDefaults.make("HomeStatsFollow")
        let store = try seeded(3, at: directory.appendingPathComponent("a.sqlite"), now: Date())
        let stats = StatsModel(store: store, observing: false, defaults: defaults)
        stats.follow(.home)
        #expect(stats.isActive)
        #expect(await awaitCondition { stats.snapshot != nil })
        try await Task.sleep(for: .milliseconds(200))
        #expect(stats.achievements.entries.isEmpty, "Home alone raises no trophies")
        stats.follow(.stats)
        #expect(await awaitCondition { !stats.achievements.entries.isEmpty })
        stats.follow(.dictionary)
        #expect(!stats.isActive)
    }

    @Test func narrowPanelsDropTheStatsColumn() {
        // The panel is the window less the 216 sidebar and its 8 inset.
        #expect(!HomeScreen.isWide(panelWidth: 900 - 224))
        #expect(HomeScreen.isWide(panelWidth: 1350 - 224))
    }

    @Test func fiveThousandTakesLoadAndScrollWithinTheBudget() async throws {
        FontRegistry.registerBundledFonts()
        let directory = TestScratch.folder("home-stats-large")
        let defaults = TestDefaults.make("HomeStatsLarge")
        let store = try seeded(5_000, at: directory.appendingPathComponent("large.sqlite"), now: Date())
        let home = HomeLogModel(store: store, observing: false)
        let stats = StatsModel(store: store, observing: false, defaults: defaults)
        let clock = ContinuousClock()
        let started = clock.now
        await home.loadText()
        await stats.load()
        let model = SettingsModel(defaults: defaults, home: home, stats: stats)
        model.page = .home
        let (view, window) = SettingsRender.host(model: model, actions: SettingsActions(), dark: false)
        defer { withExtendedLifetime(window) {} }
        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        let scroll = try #require(scrollView(in: view))
        for _ in 0..<10 {
            let limit = max(0, (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: min(limit, scroll.contentView.bounds.minY + 600)))
            scroll.reflectScrolledClipView(scroll.contentView)
            view.layoutSubtreeIfNeeded()
        }
        let elapsed = clock.now - started
        #expect(home.takes.count == HomeLogModel.limit && home.hasMore, "the list stays paged")
        #expect(stats.snapshot?.report.dictationCount == 5_000)
        #expect(elapsed < .seconds(10), "took \(elapsed)")
        print("5,000 takes: load, render and ten scrolls in \(elapsed)")
    }

    // MARK: Contrast

    private func luminance(_ colour: NSColor, over ground: NSColor) -> Double {
        let top = colour.usingColorSpace(.sRGB)!, under = ground.usingColorSpace(.sRGB)!
        let alpha = top.alphaComponent
        func channel(_ a: CGFloat, _ b: CGFloat) -> Double {
            let value = Double(a * alpha + b * (1 - alpha))
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(top.redComponent, under.redComponent) + 0.7152 * channel(top.greenComponent, under.greenComponent)
            + 0.0722 * channel(top.blueComponent, under.blueComponent)
    }

    @Test func homeAndStatsTextHoldsContrastInBothThemes() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            try #require(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
                let grounds = [DesignPalette.NS.panel, DesignPalette.NS.soft, DesignPalette.NS.surface]
                let inks = [DesignPalette.NS.ink, DesignPalette.NS.sideGlyph, DesignPalette.NS.accentText]
                for ground in grounds {
                    for ink in inks {
                        let a = luminance(ink, over: ground), b = luminance(ground, over: ground)
                        let ratio = (max(a, b) + 0.05) / (min(a, b) + 0.05)
                        #expect(ratio >= 4.5, "\(name.rawValue): \(ink) on \(ground) is \(ratio)")
                    }
                }
            }
        }
    }

    // MARK: The drawn states, for comparing by eye (set MOUTHTYPE_SETTINGS_PREVIEWS)

    private var drawnSnapshot: StatsSnapshot {
        var snapshot = StatsPagesRenderTests.snapshot
        snapshot.report.wordsToday = 534
        snapshot.report.wordsThisWeek = 5_539
        snapshot.report.wordsAllTime = 11_296
        snapshot.report.dictationCount = 49
        snapshot.report.currentStreakDays = 10
        snapshot.report.longestStreakDays = 10
        snapshot.report.averageWPM = 158
        snapshot.report.bestWPM = 202
        snapshot.report.typingWPM = 40
        snapshot.report.minutesSaved = 71
        snapshot.report.speakingMinutes = 71
        let days = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 30, 45, 35, 55, 40, 30, 0, 0, 45, 60, 40, 70, 35, 55, 65, 80, 100, 30]
        snapshot.daily = days.enumerated().map { DailyWords(day: String(format: "2026-10-%02d", $0.offset % 28 + 1), words: $0.element) }
        var hours = [Int](repeating: 0, count: 24)
        (hours[9], hours[12], hours[13], hours[15]) = (96, 100, 17, 92)
        snapshot.hourlyWords = hours
        let midnight = StatsPagesRenderTests.midnight
        snapshot.todayTakes = [(8.5, 40, 12), (11.0, 90, 30), (12.0, 180, 68)].map { hour, words, seconds in
            TodayTake(
                startedAt: Date(timeIntervalSince1970: midnight + hour * 3_600), secondsIntoDay: Int(hour * 3_600), words: words,
                durationMs: seconds * 1_000, appName: "Slack")
        }
        snapshot.records = ArcadeRecords(
            wpm: Record(value: 202, setOn: "2026-10-12"), biggestDay: Record(value: 1_900, setOn: "2026-10-12"),
            longestStreak: Record(value: 10, setOn: "2026-10-04"),
            longestDictation: Record(value: LongestDictation(words: 640, durationMs: 190_000, day: "2026-10-12"), setOn: "2026-10-12"))
        return snapshot
    }

    private func drawnStats(_ store: TranscriptStore, defaults: UserDefaults, empty: Bool = false) async -> StatsModel {
        let stats = StatsModel(store: store, observing: false, defaults: defaults)
        let snapshot = empty ? StatsSnapshot.make(samples: [], now: StatsPagesRenderTests.now, timeZone: StatsPagesRenderTests.zone) : drawnSnapshot
        stats.fetch = { _, _, _ in snapshot }
        let (instant, zone) = (StatsPagesRenderTests.now, StatsPagesRenderTests.zone)
        stats.now = { instant }
        stats.timeZoneProvider = { zone }
        await stats.load()
        try? await Task.sleep(for: .milliseconds(100))
        var extras = AchievementExtras()
        extras.days = (0..<10).map {
            AchievementExtras.Day(
                day: String(format: "2026-10-%02d", $0 + 1), takes: 5, words: 1_100 + $0 * 40, timedWords: 1_100, timedMs: 400_000)
        }
        extras.distinctApps = 3
        extras.thirdAppDay = "2026-09-30"
        let fixed = extras
        await stats.achievements.refresh(snapshot: snapshot, now: instant, timeZone: zone) { _ in fixed }
        return stats
    }

    @Test func drawnStatesRender() async throws {
        FontRegistry.registerBundledFonts()
        let directory = TestScratch.folder("home-stats-drawn")
        let defaults = TestDefaults.make("HomeStatsDrawn")
        let store = try TranscriptStore(url: directory.appendingPathComponent("drawn.sqlite"))
        let start = Calendar.current.date(bySettingHour: 10, minute: 14, second: 0, of: Date())!
        let drawn: [(Double, String?, String)] = [
            (0, "Can you move the review to Thursday afternoon? I have the planning call until two.", "Slack"),
            (
                8, "Remember to send Priya the updated agenda before the end of the day, and loop in Hove on the build status so nobody is surprised tomorrow morning when the release notes go out.",
                "Mail"
            ),
            (25, "Pick up oat milk, the good bread, and those batteries.", "Notes"),
        ]
        var ids: [String] = []
        for (ago, text, app) in drawn {
            let id = try store.begin(DictationStart(startedAt: start.addingTimeInterval(-ago * 60), target: DictationTarget(appName: app)))
            try store.recordInsertion(id, InsertionRecord(finalText: text ?? ""))
            ids.append(id)
        }
        func audio(_ id: String, ago: Double, completed: Bool = true) -> RecoverableDictation {
            RecoverableDictation(
                id: id, startedAt: start.addingTimeInterval(-ago * 60), audioURL: URL(fileURLWithPath: "/tmp/\(id).wav"), seconds: 7,
                isPartial: false, isCompleted: completed)
        }
        let home = HomeLogModel(store: store, observing: false)
        home.audioPlayer = SilentPlayer()
        await home.loadText()
        home.attach([audio(ids[0], ago: 0), audio(ids[1], ago: 8), audio("lost", ago: 13, completed: false)])
        home.togglePlayback(try #require(home.takes.first { $0.id == ids[1] }))
        let nothing = HomeLogModel(store: try TranscriptStore(url: directory.appendingPathComponent("none.sqlite")), observing: false)
        await nothing.loadText()
        let none = HomeLogModel(store: store, observing: false)
        none.query = "zebra"
        await none.loadText()
        let diagnostics = SettingsDiagnostics()
        diagnostics.microphoneStatus = .authorized
        diagnostics.accessibilityGranted = false
        diagnostics.hotkeyHealth = .listening
        let stats = await drawnStats(store, defaults: defaults)
        let emptyStats = await drawnStats(store, defaults: TestDefaults.make("HomeStatsDrawnEmpty"), empty: true)
        let compact = NSSize(width: 900, height: 620)
        for dark in [false, true] {
            let theme = dark ? "dark" : "light"
            func save(_ name: String, _ home: HomeLogModel, _ stats: StatsModel, page: SettingsPage = .home, size: NSSize = SettingsTheme.windowSize, actions: SettingsActions = SettingsActions())
                throws
            {
                let model = SettingsModel(defaults: defaults, home: home, stats: stats)
                model.page = page
                try SettingsRender.save(try SettingsRender.render(model: model, actions: actions, dark: dark, size: size), name: "\(name)-\(theme)")
            }
            try save("drawn-home", home, stats)
            try save("drawn-home-900", home, stats, size: compact)
            try save("drawn-home-attention", home, stats, actions: SettingsActions(diagnostics: diagnostics))
            try save("drawn-home-empty", nothing, emptyStats)
            try save("drawn-home-search-none", none, stats)
            try save("drawn-stats", home, stats, page: .stats)
            try save("drawn-stats-full", home, stats, page: .stats, size: NSSize(width: 1350, height: 2150))
            try save("drawn-stats-900", home, stats, page: .stats, size: NSSize(width: 900, height: 2300))
            try save("drawn-stats-empty", home, emptyStats, page: .stats)
            let paused = HomePage(
                model: home, resumeHistory: {}, title: HomeTitle(shortcut: "Caps Lock", toggles: true), stats: stats)
            try SettingsRender.save(
                try SettingsRender.render(HomeScreen(page: paused), dark: dark, size: NSSize(width: 1126, height: 700)), name: "drawn-home-paused-\(theme)")
            var selecting = HomePage(model: home, stats: stats)
            selecting.startsSelecting = true
            let (view, window) = SettingsRender.host(HomeScreen(page: selecting), dark: dark, size: NSSize(width: 1126, height: 700))
            try await Task.sleep(for: .milliseconds(150))
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try SettingsRender.save(bitmap, name: "drawn-home-selecting-\(theme)")
            withExtendedLifetime(window) {}
        }
    }
}
