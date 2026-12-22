import AppKit
import Testing
import SwiftUI
@testable import MouthtypeCore
@testable import MouthtypeMac

@MainActor private final class RenderHistoryPlayer: HistoryAudioPlaying {
    func play(_ url: URL, finished: @escaping @MainActor (Bool) -> Void) throws {}
    func stop() {}
}

@MainActor @Suite(.serialized) struct HomeRenderTests {
    @Test func homeRendersSampleTakesWithoutTruncatingText() async throws {
        let name = "HomeRenderTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        FontRegistry.registerBundledFonts()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-home-render-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("mouthtype.sqlite"))
        let now = Date()
        let samples: [(Double, String, String?)] = [
            (1, "Can you move the review to Thursday afternoon? I have the planning call until two.", "Slack"),
            (
                9, "Remember to send Priya the updated agenda before the end of the day, and loop in Hove on the build status so nobody is surprised tomorrow morning when the release notes go out.",
                "Mail"
            ),
            (26, "Pick up oat milk, the good bread, and those batteries.", "Notes"),
        ]
        var finishedID = ""
        for (minutesAgo, text, app) in samples {
            let id = try store.begin(DictationStart(startedAt: now.addingTimeInterval(-minutesAgo * 60), target: DictationTarget(appName: app)))
            try store.recordInsertion(id, InsertionRecord(finalText: text))
            if app == "Mail" { finishedID = id }
        }
        let home = HomeLogModel(store: store)
        await home.loadText()
        home.attach([
            RecoverableDictation(
                id: finishedID, startedAt: now.addingTimeInterval(-9 * 60),
                audioURL: URL(fileURLWithPath: "/tmp/finished.wav"), seconds: 30, isPartial: false, isCompleted: true),
            RecoverableDictation(
                id: "sample-lost", startedAt: now.addingTimeInterval(-14 * 60),
                audioURL: URL(fileURLWithPath: "/tmp/sample.wav"), seconds: 7, isPartial: false),
        ])
        #expect(home.takes.count == 4)
        #expect(home.takes.compactMap(\.text).contains(samples[1].1))
        home.audioPlayer = RenderHistoryPlayer()
        home.togglePlayback(try #require(home.takes.first(where: { $0.id == finishedID })))
        let model = SettingsModel(defaults: defaults, home: home)
        let actions = SettingsActions()
        model.page = .home
        let bitmap = try SettingsRender.render(model: model, actions: actions, dark: false)
        #expect(bitmap.pixelsWide >= 900 && bitmap.pixelsHigh >= 620)
        try SettingsRender.save(bitmap, name: "home-light")
        try SettingsRender.save(try SettingsRender.render(model: model, actions: actions, dark: true), name: "home-dark")
        try SettingsRender.save(try SettingsRender.renderModal(model: model, actions: actions, dark: false), name: "general-light")
        model.setHistoryPaused(true)
        try SettingsRender.save(try SettingsRender.render(model: model, actions: actions, dark: false), name: "home-paused-light")
        try SettingsRender.save(try SettingsRender.render(model: model, actions: actions, dark: true), name: "home-paused-dark")
        model.setHistoryPaused(false)
        home.requestDelete(try #require(home.takes.first))
        #expect(home.confirmingDeleteID == home.takes.first?.id)
        try SettingsRender.save(try SettingsRender.render(model: model, actions: actions, dark: false), name: "home-delete-confirm-light")
        home.deactivate()
        let search = HomeLogModel(store: store, observing: false)
        search.query = "review"
        await search.loadText()
        #expect(search.takes.count == 1)
        let searchModel = SettingsModel(defaults: defaults, home: search)
        searchModel.page = .home
        try SettingsRender.save(try SettingsRender.render(model: searchModel, actions: actions, dark: false), name: "home-search-light")
        try SettingsRender.save(try SettingsRender.render(model: searchModel, actions: actions, dark: true), name: "home-search-dark")
        search.deactivate()
        let empty = HomeLogModel(store: store, observing: false)
        empty.query = "no such words"
        await empty.loadText()
        #expect(empty.takes.isEmpty)
        #expect(empty.emptyMessage == "No takes match \"no such words\".")
        let emptyModel = SettingsModel(defaults: defaults, home: empty)
        emptyModel.page = .home
        try SettingsRender.save(try SettingsRender.render(model: emptyModel, actions: actions, dark: false), name: "home-no-match-light")
    }

    @Test func rerunSheetKeepsBothSavedVersionsCopyableAfterAudioExpires() async throws {
        FontRegistry.registerBundledFonts()
        let defaultsName = "HomeRerunRender-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(defaultsName)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try TranscriptStore(url: directory.appendingPathComponent("sample.sqlite"))
        let original = "Can you move the review to Thursday afternoon? I have the planning call until two."
        let rerun = "Can you move the review to Thursday afternoon? I have the planning call until 2"
        let startedAt = Date()
        let id = try store.begin(DictationStart(startedAt: startedAt, target: DictationTarget(appName: "Slack")))
        try store.recordInsertion(id, InsertionRecord(finalText: original))
        let saved = try store.saveRerun(id: id, original: original, text: rerun)
        try #require(saved)
        let audio = RecoverableDictation(
            id: id, startedAt: startedAt, audioURL: directory.appendingPathComponent("fixture.wav"),
            seconds: 7, isPartial: false, isCompleted: true)
        let actions = SettingsActions()

        for audioExpired in [false, true] {
            var copied: [String] = []
            let home = HomeLogModel(store: store, copy: { copied.append($0) }, observing: false)
            let model = SettingsModel(defaults: defaults, home: home)
            model.page = .home
            await home.loadText()
            home.attach(audioExpired ? [] : [audio])
            let take = try #require(home.takes.first(where: { $0.id == id }))
            #expect(take.text == original)
            #expect(take.rerunText == rerun)
            #expect(take.recoverable == (audioExpired ? nil : audio))
            home.copy(take)
            home.copyRerun(take)
            #expect(copied == [original, rerun])

            for dark in [false, true] {
                let view = ZStack {
                    SettingsView(model: model, actions: actions, solid: true, favicons: SettingsRender.favicons)
                    Color.black.opacity(0.22)
                    TakeRerunSheet(id: id, home: home)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .shadow(radius: 18, y: 6)
                }
                let bitmap = try SettingsRender.render(view, dark: dark, size: SettingsTheme.windowSize)
                #expect(bitmap.pixelsWide >= 900 && bitmap.pixelsHigh >= 620)
                let state = audioExpired ? "expired" : "saved"
                let appearance = dark ? "dark" : "light"
                try SettingsRender.save(bitmap, name: "home-rerun-\(state)-\(appearance)")
            }
        }
    }

    @Test func copyAndPlaybackKeepTheTakeRowHeightStable() throws {
        FontRegistry.registerBundledFonts()
        var copied: String?
        let home = HomeLogModel(copy: { copied = $0 }, observing: false)
        home.audioPlayer = RenderHistoryPlayer()
        let take = HomeTake(
            id: "stable-row", startedAt: Date(),
            text: "Remember to send Priya the updated agenda before the end of the day, and loop in Hove on the build status so nobody is surprised tomorrow morning.",
            appName: "Mail",
            recoverable: RecoverableDictation(
                id: "stable-row", startedAt: Date(), audioURL: URL(fileURLWithPath: "/tmp/stable-row.wav"),
                seconds: 10, isPartial: false, isCompleted: true))
        let widths: [CGFloat] = [480, 510, 540, 570, 600]
        func heights() -> [CGFloat] {
            widths.map { width in
                NSHostingView(rootView: HomeTakeRow(take: take, model: home).frame(width: width)).fittingSize.height
            }
        }
        let idle = heights()
        home.copy(take)
        #expect(copied == take.text)
        #expect(home.lastCopiedID == take.id)
        #expect(heights() == idle)
        home.togglePlayback(take)
        #expect(home.playingID == take.id)
        #expect(heights() == idle)
        home.togglePlayback(take)
        #expect(home.playingID == nil)
        #expect(heights() == idle)
    }

    @Test func homeShowsAttentionBannerOnlyWhileDiagnosticsNeedAttention() throws {
        FontRegistry.registerBundledFonts()
        let diagnostics = SettingsDiagnostics()
        diagnostics.microphoneStatus = .denied
        diagnostics.accessibilityGranted = true
        diagnostics.hotkeyHealth = .listening
        #expect(diagnostics.attentionText == "Microphone access needed…")
        func height(_ attention: String?) -> CGFloat {
            let page = HomePage(model: HomeLogModel(store: nil, observing: false), attention: attention)
            return NSHostingView(rootView: page.frame(width: 700)).fittingSize.height
        }
        let withBanner = height(diagnostics.attentionText)
        diagnostics.microphoneStatus = .authorized
        #expect(diagnostics.attentionText == nil)
        let without = height(diagnostics.attentionText)
        #expect(withBanner > without, "the banner adds a row only while attentionText is set")
    }

    @Test func fixOpensTheHealthPage() throws {
        let name = "HomeAttentionFix-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = SettingsModel(defaults: defaults)
        let diagnostics = SettingsDiagnostics()
        diagnostics.microphoneStatus = .denied
        let page = SettingsView(model: model, actions: SettingsActions(diagnostics: diagnostics)).homePage
        #expect(page.attention != nil)
        page.fix()
        #expect(model.settingsOpen && model.modalPage == .health)
    }
}
