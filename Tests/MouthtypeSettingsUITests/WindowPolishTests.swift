import AppKit
@testable import MouthtypeCore
import MouthtypeTestSupport
import SwiftUI
import Testing
import os

@testable import MouthtypeMac

@MainActor private final class SilentPlayer: HistoryAudioPlaying {
    func play(_ url: URL, finished: @escaping @MainActor (Bool) -> Void) throws { throw CocoaError(.fileReadCorruptFile) }
    func stop() {}
}

/// Errors in one red, ways out of dead ends, and nothing said twice.
@MainActor @Suite(.serialized) struct WindowPolishTests {
    /// One element of a hosted view's accessibility tree.
    private struct Element {
        var id: String?
        var label: String?
        var enabled: Bool?
    }

    private func elements(_ element: Any, depth: Int = 0) -> [Element] {
        guard depth < 40, let object = element as? NSObject else { return [] }
        func value(_ key: String, if selector: String) -> Any? {
            object.responds(to: NSSelectorFromString(selector)) ? object.value(forKey: key) : nil
        }
        let found = Element(
            id: value("accessibilityIdentifier", if: "accessibilityIdentifier") as? String,
            label: value("accessibilityLabel", if: "accessibilityLabel") as? String,
            enabled: value("accessibilityEnabled", if: "isAccessibilityEnabled") as? Bool)
        let children = value("accessibilityChildren", if: "accessibilityChildren") as? [Any] ?? []
        return [found] + children.flatMap { elements($0, depth: depth + 1) }
    }

    private func accessibleHost<Content: View>(_ content: Content, size: NSSize) -> (NSHostingView<AnyView>, NSWindow) {
        FontRegistry.registerBundledFonts()
        _ = NSApplication.shared
        // SwiftUI only builds its accessibility tree for a process that says an assistive client is there.
        NSApp.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: true), with: "AXEnhancedUserInterface")
        return SettingsRender.host(content, dark: false, size: size)
    }

    private func drawn<Content: View>(_ content: Content, size: NSSize) async throws -> [Element] {
        let (view, window) = accessibleHost(content, size: size)
        defer { withExtendedLifetime(window) {} }
        try await Task.sleep(for: .milliseconds(300))
        view.layoutSubtreeIfNeeded()
        return elements(view)
    }

    private func picture<Content: View>(_ content: Content, dark: Bool, size: NSSize, name: String? = nil) throws -> NSBitmapImageRep {
        FontRegistry.registerBundledFonts()
        // A scroll view keeps the top of a tall page in the picture.
        let page = ScrollView { content.padding(20).frame(maxWidth: .infinity, alignment: .leading) }.background(DesignPalette.panel)
        let bitmap = try SettingsRender.render(page, dark: dark, size: size)
        if let name { try SettingsRender.save(bitmap, name: "\(name)-\(dark ? "dark" : "light")") }
        return bitmap
    }

    /// Pixels in the danger red, down to `height` points. The sidebar's paler red doesn't count in dark, and no grey does.
    private func red(_ bitmap: NSBitmapImageRep, width: CGFloat, height: CGFloat? = nil) -> Int {
        let bitmap = SettingsRender.srgb(bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / width
        let rows = height.map { min(bitmap.pixelsHigh, Int($0 * scale)) } ?? bitmap.pixelsHigh
        var count = 0
        for y in 0..<rows {
            for x in 0..<bitmap.pixelsWide {
                guard let colour = bitmap.colorAt(x: x, y: y) else { continue }
                let r = colour.redComponent
                if r > 0.6, colour.greenComponent < r * 0.48, colour.blueComponent < r * 0.48 { count += 1 }
            }
        }
        return count
    }

    private func oneTake(_ name: String) throws -> (HomeLogModel, TranscriptStore, String) {
        let store = try TranscriptStore(url: TestScratch.folder(name).appendingPathComponent("log.sqlite"))
        let id = try store.begin(DictationStart(startedAt: Date(), target: DictationTarget(appName: "Notes")))
        try store.recordInsertion(id, InsertionRecord(finalText: "Book the table for seven."))
        return (HomeLogModel(store: store, observing: false), store, id)
    }

    // MARK: One red

    @Test(arguments: [false, true]) func homeErrorsAreRed(dark: Bool) async throws {
        let size = NSSize(width: 700, height: 420)
        for failure in ["export", "playback", "delete"] {
            let (home, _, id) = try oneTake("polish-home-\(failure)")
            await home.loadText()
            #expect(try red(picture(HomePage(model: home), dark: dark, size: size), width: size.width) == 0, "\(failure), before")
            switch failure {
            case "export":
                let nowhere = TestScratch.folder("polish-nowhere").appendingPathComponent("gone/history.md")
                #expect(await !home.exportHistory(to: nowhere))
                #expect(home.exportError != nil)
            case "playback":
                home.audioPlayer = SilentPlayer()
                home.attach([
                    RecoverableDictation(
                        id: id, startedAt: Date(), audioURL: URL(fileURLWithPath: "/not-opened.wav"), seconds: 3, isPartial: false,
                        isCompleted: true)
                ])
                home.togglePlayback(try #require(home.takes.first))
                #expect(home.playbackError != nil)
            default:
                home.isRecovering = { _ in true }
                #expect(await !home.delete(id))
                #expect(home.deleteError != nil)
            }
            let bitmap = try picture(HomePage(model: home), dark: dark, size: size, name: "home-\(failure)-error")
            #expect(red(bitmap, width: size.width) > 0, "\(failure)")
        }
    }

    @Test(arguments: [false, true]) func clickAgainToDeleteIsRed(dark: Bool) async throws {
        let (home, _, _) = try oneTake("polish-confirm")
        await home.loadText()
        home.delay = { _ in try? await Task.sleep(for: .seconds(60)) }
        home.requestDelete(try #require(home.takes.first))
        let size = NSSize(width: 700, height: 420)
        #expect(try red(picture(HomePage(model: home), dark: dark, size: size), width: size.width) > 0)
    }

    @Test(arguments: [false, true]) func failuresElsewhereAreRed(dark: Bool) async throws {
        let size = NSSize(width: 700, height: 300)
        let line = try picture(WordsErrorLine(text: "Couldn't save this spelling."), dark: dark, size: size)
        #expect(red(line, width: size.width) > 0)
        let banner = try picture(HomeAttentionBanner(attention: .serious("Microphone access needed…"), fix: {}), dark: dark, size: size)
        #expect(red(banner, width: size.width) > 0)

        let card = NSSize(width: 290, height: 260)
        let failed = try picture(HomeStatsPanel(card: .failed), dark: dark, size: card, name: "home-stats-failed-card")
        #expect(red(failed, width: card.width) > 0)
        #expect(try red(picture(HomeStatsPanel(card: .unavailable), dark: dark, size: card), width: card.width) == 0)

        let store = try TranscriptStore(url: TestScratch.folder("polish-stats-error").appendingPathComponent("log.sqlite"))
        let stats = StatsModel(store: store, observing: false, defaults: TestDefaults.make("WindowPolish"))
        stats.fetch = { _, _, _ in throw CocoaError(.fileReadCorruptFile) }
        await stats.load()
        #expect(stats.error != nil)
        let page = NSSize(width: 800, height: 700)
        let bitmap = try picture(StatsHostPage(model: stats), dark: dark, size: page, name: "stats-load-error")
        // Only the line at the top: the trophies further down have their own colours.
        #expect(red(bitmap, width: page.width, height: 45) > 0)
    }

    // MARK: Failed stats

    @Test func tryAgainReloadsOnceHoweverOftenItIsPressed() async throws {
        let store = try TranscriptStore(url: TestScratch.folder("polish-retry").appendingPathComponent("log.sqlite"))
        let stats = StatsModel(store: store, observing: false, defaults: TestDefaults.make("WindowPolish"))
        var watches = 0
        stats.startObservation = { _, _, _, _, _ in
            watches += 1
            return nil
        }
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let snapshot = StatsPagesRenderTests.snapshot
        stats.fetch = { _, _, _ in
            let read = reads.withLock { (count: inout Int) -> Int in
                count += 1
                return count
            }
            if read == 1 { throw CocoaError(.fileReadCorruptFile) }
            return snapshot
        }
        stats.activate()
        defer { stats.deactivate() }
        await stats.load()
        #expect(HomeStatsCard(stats) == .failed)

        let retry = HomeStatsRetry()
        let first = retry.start(stats)
        #expect(first != nil && retry.isRunning)
        #expect(retry.start(stats) == nil)
        await first?.value
        #expect(!retry.isRunning)
        #expect(reads.withLock { $0 } == 2)
        #expect(watches == 2, "a good read watches the store again")
        guard case .numbers = HomeStatsCard(stats) else {
            Issue.record("\(HomeStatsCard(stats))")
            return
        }
    }

    // MARK: Bars

    @Test(arguments: [false, true]) func aPlainStatsBarHoldsThreeToOne(dark: Bool) throws {
        let size = NSSize(width: 120, height: 76)
        let bars = StatsBars(values: [1, 1], highlight: 1).frame(width: 100).padding(10).background(DesignPalette.panel)
        let bitmap = SettingsRender.srgb(try SettingsRender.render(bars, dark: dark, size: size))
        let scale = CGFloat(bitmap.pixelsWide) / size.width
        func luminance(_ x: CGFloat, _ y: CGFloat) throws -> CGFloat {
            let colour = try #require(bitmap.colorAt(x: Int(x * scale), y: Int(y * scale)))
            let parts = [colour.redComponent, colour.greenComponent, colour.blueComponent].map {
                $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * parts[0] + 0.7152 * parts[1] + 0.0722 * parts[2]
        }
        let (bar, ground) = (try luminance(34, 38), try luminance(3, 3))
        let ratio = (max(bar, ground) + 0.05) / (min(bar, ground) + 0.05)
        #expect(ratio >= 3, "\(ratio)")
    }

    // MARK: Search

    @Test func aSearchThatFindsNothingCanBeCleared() async throws {
        let (home, _, id) = try oneTake("polish-search")
        let (view, window) = accessibleHost(HomePage(model: home), size: NSSize(width: 700, height: 420))
        defer { withExtendedLifetime(window) {} }
        home.searchDebounce = .zero
        try #require(await awaitCondition { home.takes.map(\.id) == [id] })
        home.searchText = "zebra"
        try #require(await awaitCondition { home.showsClearSearch })
        let hasClearButton = await awaitCondition {
            view.layoutSubtreeIfNeeded()
            return elements(view).contains { $0.id == "home-clear-search" }
        }
        #expect(hasClearButton, "under the message")
        #expect(elements(view).contains { $0.id == "home-search-clear" }, "in the field")

        home.clearSearch()
        #expect(home.searchText.isEmpty && home.query.isEmpty && !home.showsClearSearch)
        #expect(await awaitCondition { home.takes.map(\.id) == [id] })
    }

    // MARK: Style

    @Test func aMistypedAddressLeavesStyleUsableAndRulesThatCannotBeReadLockIt() async throws {
        let model = SettingsModel(defaults: TestDefaults.make("WindowPolish"))
        model.addContextSite(.email, domain: "fastmail.com")
        func expectControls(enabled: Bool) async throws {
            let found = try await drawn(StylePage(model: model, initialTab: .context(.email)), size: SettingsTheme.windowSize)
            for id in ["style-add-member", "style-member-tone"] {
                let states = found.filter { $0.id == id }.compactMap(\.enabled)
                #expect(!states.isEmpty && states.allSatisfy { $0 == enabled }, "\(id): \(states)")
            }
        }
        model.addContextSite(.email, domain: "not a domain")
        #expect(model.styleAddressMistake != nil && !model.styleRulesUnreadable)
        try await expectControls(enabled: true)

        model.defaults.set(Data("not rules".utf8), forKey: AppCleanupStyles.preferenceKey)
        model.reloadAppStyles()
        #expect(model.styleRulesUnreadable && model.styleAddressMistake == nil)
        try await expectControls(enabled: false)
    }

    // MARK: Transcribe

    @Test func statusShowsOnceForOneFileAndPerRowForSeveral() async throws {
        let queue = FileTranscriptionQueue(makeJob: { throw CocoaError(.featureUnsupported) }, copy: { _ in })
        let view = FileTranscriptionView(queue: queue, choose: {}, save: {}, saveAll: {}, clearFinished: {}, remove: { _ in })
        func found() async throws -> [Element] { try await drawn(view, size: FileTranscriptionView.size) }

        let empty = try await found()
        #expect(empty.contains { $0.id == "file-copy" })
        #expect(!empty.contains { $0.id == "file-status" })

        queue.add([URL(fileURLWithPath: "/not-opened/a.wav")])
        #expect(try await found().contains { $0.id == "file-status" })

        queue.add([URL(fileURLWithPath: "/not-opened/b.wav")])
        let several = try await found()
        #expect(!several.contains { $0.id == "file-status" })
        for name in ["a.wav", "b.wav"] {
            #expect(several.contains { $0.label?.hasPrefix(name + ", ") == true }, "\(name) has no status row")
        }
    }

    // MARK: Import notes

    @Test func theImportNoteShowsOnlyWhenImportIsAvailable() async throws {
        let fixture = try HistoryImportFixture()
        defer { fixture.tearDown() }
        let history = HistoryImportView(importer: fixture.model)
        let url = try fixture.file([("first words", "2026-10-09T10:00:00Z")])
        await fixture.preview(url)
        #expect(history.footnote == "Nothing is written until you import." && history.blockedReason == nil)

        fixture.model.blocker = { "Finish or cancel the current dictation first." }
        #expect(history.blockedReason == "Finish or cancel the current dictation first.")
        #expect(history.footnote == history.blockedReason)
        let size = NSSize(width: HistoryImportView.width, height: 620)
        #expect(try red(SettingsRender.render(history, dark: true, size: size), width: size.width) > 0)
        fixture.model.blocker = { nil }

        await fixture.preview(url, source: .typeWhisper)
        #expect(history.footnote.isEmpty)

        let settings = SettingsImportView(transfer: fixture.settings.model.transfer)
        fixture.settings.preview(try SettingsTransferFixture.file(settings: ["pill.position": "top"]))
        #expect(settings.footnote == "Nothing changes until you import.")
        fixture.settings.preview(try SettingsTransferFixture.file())
        #expect(settings.footnote.isEmpty)
        fixture.settings.preview(Data("nope".utf8))
        #expect(settings.footnote.isEmpty)
    }
}
