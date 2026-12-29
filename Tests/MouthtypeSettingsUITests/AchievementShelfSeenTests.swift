import AppKit
import MouthtypeCore
import MouthtypeTestSupport
import SwiftUI
import Testing

@testable import MouthtypeMac

/// What's on the page under test.
@MainActor @Observable private final class Page {
    var isOnStats = true
}

private struct LongPage: View {
    let page: Page
    let model: AchievementModel

    var body: some View {
        if page.isOnStats {
            ScrollView {
                VStack(spacing: 0) {
                    StatsRecentTrophies(model: model, today: "2026-10-18")
                    Color.clear.frame(height: 3_000)
                    AchievementShelfCard(model: model, today: "2026-10-18")
                }
            }
        }
    }
}

@MainActor @Suite(.serialized) struct AchievementShelfSeenTests {
    private let defaults = TestDefaults.make("shelf-seen")

    /// A model with a trophy earned since the shelf was last seen.
    private func model() async -> AchievementModel {
        let model = AchievementModel(defaults: defaults)
        var snapshot = StatsSnapshot.make(samples: [], now: StatsPagesRenderTests.now, timeZone: StatsPagesRenderTests.zone)
        for words in [0, 20_000] {
            snapshot.report.wordsAllTime = words
            snapshot.report.dictationCount = words == 0 ? 0 : 5
            await model.refresh(snapshot: snapshot, now: StatsPagesRenderTests.now, timeZone: StatsPagesRenderTests.zone) { _ in
                AchievementExtras()
            }
        }
        #expect(model.hasNew && !isSeen)
        return model
    }

    private var isSeen: Bool { AchievementStore(defaults: defaults).seen.contains("four_figures") }

    private func settle(_ view: NSView) async throws {
        for _ in 0..<5 {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        view as? NSScrollView ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    private func scroll(_ view: NSView, toBottom: Bool) async throws {
        let scroll = try #require(scrollView(in: view))
        let document = try #require(scroll.documentView)
        let bottom = document.frame.height - scroll.contentView.bounds.height
        let top = document.isFlipped ? 0 : bottom
        scroll.contentView.scroll(to: NSPoint(x: 0, y: toBottom ? bottom - top : top))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(view)
    }

    private func host(_ content: some View) async throws -> (NSView, NSWindow) {
        FontRegistry.registerBundledFonts()
        let (view, window) = SettingsRender.host(content, dark: false, size: NSSize(width: 800, height: 500))
        try await settle(view)
        return (view, window)
    }

    @Test func aShelfOffScreenIsSeenOnlyOnceScrolledToAndKeepsItsTagsUntilItLeaves() async throws {
        let model = await model()
        let (view, window) = try await host(LongPage(page: Page(), model: model))
        defer { withExtendedLifetime(window) {} }
        #expect(!isSeen && model.hasNew)
        try await scroll(view, toBottom: true)
        #expect(isSeen)
        #expect(model.hasNew, "the tags stay while it is on screen")
        try await scroll(view, toBottom: false)
        #expect(!model.hasNew)
    }

    @Test func leavingWithoutScrollingKeepsThemNew() async throws {
        let model = await model()
        let page = Page()
        let (view, window) = try await host(LongPage(page: page, model: model))
        defer { withExtendedLifetime(window) {} }
        page.isOnStats = false
        try await settle(view)
        #expect(!isSeen && model.hasNew)
    }

    @Test func leavingAfterSeeingClearsThem() async throws {
        let model = await model()
        let page = Page()
        let (view, window) = try await host(LongPage(page: page, model: model))
        defer { withExtendedLifetime(window) {} }
        try await scroll(view, toBottom: true)
        page.isOnStats = false
        try await settle(view)
        #expect(isSeen && !model.hasNew)
    }

    /// The recent column's Show, and a synced or imported setting, both come to this.
    @Test func showingTheShelfFromTheTopWaitsUntilItIsScrolledTo() async throws {
        let model = await model()
        model.setShelfHidden(true)
        let (view, window) = try await host(LongPage(page: Page(), model: model))
        defer { withExtendedLifetime(window) {} }
        model.setShelfHidden(false)
        try await settle(view)
        #expect(!isSeen && model.hasNew)
        try await scroll(view, toBottom: true)
        #expect(isSeen)
    }

    @Test func aShelfOutsideAScrollViewIsSeen() async throws {
        let model = await model()
        let (view, window) = try await host(AchievementShelfCard(model: model, today: "2026-10-18"))
        defer { withExtendedLifetime(window) {} }
        _ = view
        #expect(isSeen && model.hasNew)
    }
}
