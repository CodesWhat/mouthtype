import AppKit
import MouthtypeCore
import MouthtypeTestSupport
import SwiftUI
import Testing

@testable import MouthtypeMac

/// The card beside the Home list is there in every state, and the list keeps one width under it.
@MainActor @Suite(.serialized) struct HomeStatsCardTests {
    private static let states = ["numbers", "first-time", "loading", "failed", "nothing-recent", "no-store"]

    @MainActor private final class Frames { var rect: [HomePart: CGRect] = [:] }

    /// A stats model held in `state`: nothing it does on screen reads again.
    private func stats(_ state: String, directory: URL, defaults: UserDefaults) async throws -> StatsModel {
        guard state != "no-store" else { return StatsModel(observing: false, defaults: defaults) }
        let store = try TranscriptStore(url: directory.appendingPathComponent("\(state)-\(UUID().uuidString).sqlite"))
        let stats = StatsModel(store: store, observing: false, defaults: defaults)
        stats.startObservation = { _, _, _, _, _ in nil }
        var snapshot = StatsSnapshot.make(samples: [], now: StatsPagesRenderTests.now, timeZone: StatsPagesRenderTests.zone)
        if state == "numbers" || state == "nothing-recent" {
            snapshot = StatsPagesRenderTests.snapshot
        }
        if state == "nothing-recent" {
            snapshot.report.wordsToday = 0
            snapshot.report.wordsThisWeek = 0
            snapshot.report.currentStreakDays = 0
            snapshot.report.minutesSaved = 0
        }
        let fixed = snapshot
        stats.fetch = { _, _, _ in
            if state == "failed" { throw CocoaError(.fileReadCorruptFile) }
            return fixed
        }
        if state != "loading" { await stats.load() }
        return stats
    }

    private func emptyLog(_ directory: URL) async throws -> HomeLogModel {
        let home = HomeLogModel(
            store: try TranscriptStore(url: directory.appendingPathComponent("log-\(UUID().uuidString).sqlite")), observing: false)
        await home.loadText()
        return home
    }

    private func frames(_ home: HomeLogModel, _ stats: StatsModel, width: CGFloat) async throws -> [HomePart: CGRect] {
        let frames = Frames()
        let page = HomePage(model: home, stats: stats, onFrame: { frames.rect[$0] = $1 })
        let (view, window) = SettingsRender.host(HomeScreen(page: page), dark: false, size: NSSize(width: width, height: 700))
        defer { withExtendedLifetime(window) {} }
        let parts: [HomePart] = HomeScreen.isWide(panelWidth: width) ? [.page, .title, .list, .card] : [.page, .title, .list]
        #expect(await awaitCondition { parts.allSatisfy { frames.rect[$0] != nil } })
        view.layoutSubtreeIfNeeded()
        return frames.rect
    }

    @Test func eachStateHasItsOwnCard() async throws {
        let directory = TestScratch.folder("home-card-states")
        let defaults = TestDefaults.make("HomeStatsCard")
        var cards: [String: HomeStatsCard] = [:]
        for state in Self.states {
            cards[state] = HomeStatsCard(try await stats(state, directory: directory, defaults: defaults))
        }
        guard case .numbers = cards["numbers"] else {
            Issue.record("numbers: \(String(describing: cards["numbers"]))")
            return
        }
        #expect(cards["first-time"] == .firstTime)
        #expect(cards["loading"] == .loading)
        #expect(cards["failed"] == .failed)
        #expect(cards["no-store"] == .unavailable)
        #expect(cards["nothing-recent"] == .nothingRecent)
        #expect(HomeStatsCard(nil) == .unavailable)
        #expect(HomeStatsCard.loading.message == nil)
        #expect(HomeStatsCard.firstTime.message == HomeStats.emptyText)
        #expect(HomeStatsCard.unavailable.message == "Stats aren’t available right now.")
        #expect(HomeStatsCard.failed.message == "Stats aren’t available right now.")
        #expect(HomeStatsCard.nothingRecent.message == "Nothing this week yet.")
    }

    @Test func theCardSitsBesideTheTitleAndTheListNeverChangesWidth() async throws {
        FontRegistry.registerBundledFonts()
        let directory = TestScratch.folder("home-card-width")
        let defaults = TestDefaults.make("HomeStatsCard")
        let home = try await emptyLog(directory)
        var widths: [CGFloat] = []
        for state in Self.states {
            let rect = try await frames(home, try await stats(state, directory: directory, defaults: defaults), width: 1_126)
            let page = try #require(rect[.page]), title = try #require(rect[.title])
            let list = try #require(rect[.list]), card = try #require(rect[.card])
            widths.append(list.width)
            #expect(card.minY == title.minY, "\(state): card at \(card.minY), title at \(title.minY)")
            #expect(card.width == HomePage.sideWidth, "\(state)")
            #expect(list.maxX + HomePage.sideGap <= card.minX + 0.5, "\(state): the list runs under the card")
            #expect(page.height >= card.height && page.height >= list.maxY, "\(state): page \(page.height), card \(card.height)")
        }
        #expect(Set(widths).count == 1, "\(widths)")
    }

    @Test func aNarrowWindowHasNoCard() async throws {
        let directory = TestScratch.folder("home-card-narrow")
        let model = try await stats("first-time", directory: directory, defaults: TestDefaults.make("HomeStatsCard"))
        let rect = try await frames(try await emptyLog(directory), model, width: 676)
        #expect(rect[.card] == nil)
        #expect(rect[.list]?.width == rect[.page]?.width)
    }

    @Test func onlyAnUntouchedLogShowsTheOutlineRows() async throws {
        let home = try await emptyLog(TestScratch.folder("home-card-outline"))
        #expect(home.showsFirstTimeOutline)
        home.query = "zebra"
        await home.loadText()
        #expect(!home.showsFirstTimeOutline)
    }

    /// Set MOUTHTYPE_SETTINGS_PREVIEWS to look at them.
    @Test(arguments: [false, true]) func theCardStatesRender(dark: Bool) async throws {
        FontRegistry.registerBundledFonts()
        let directory = TestScratch.folder("home-card-render")
        let defaults = TestDefaults.make("HomeStatsCard")
        let home = try await emptyLog(directory)
        let theme = dark ? "dark" : "light"
        let shots = ["first-time", "loading", "failed", "nothing-recent", "numbers"].map { ($0, SetupWindow.contentSize) }
        for (state, size) in shots + [("first-time", SetupWindow.minimumSize)] {
            let model = SettingsModel(defaults: defaults, home: home, stats: try await stats(state, directory: directory, defaults: defaults))
            model.page = .home
            let bitmap = try SettingsRender.render(model: model, actions: SettingsActions(), dark: dark, size: size)
            try SettingsRender.save(bitmap, name: "home-card-\(state)-\(Int(size.width))-\(theme)")
        }
        let searched = try await emptyLog(directory)
        searched.query = "zebra"
        await searched.loadText()
        let model = SettingsModel(defaults: defaults, home: searched, stats: try await stats("numbers", directory: directory, defaults: defaults))
        model.page = .home
        try SettingsRender.save(
            try SettingsRender.render(model: model, actions: SettingsActions(), dark: dark, size: SetupWindow.contentSize),
            name: "home-card-no-match-\(theme)")
    }
}
