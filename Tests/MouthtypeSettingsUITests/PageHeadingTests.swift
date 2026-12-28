import AppKit
import MouthtypeTestSupport
import SwiftUI
import Testing
import MouthtypeCore
@testable import MouthtypeMac

/// Each sidebar page's heading is `SettingsPage.headline`, which the UI smoke test looks for. That test only runs in CI, so this
/// reads the headings from the real window here. Home is left out: its heading is the user's shortcut.
@MainActor @Suite(.serialized) struct PageHeadingTests {
    private final class Titles: @unchecked Sendable { var shown: [String] = [] }

    @Test(arguments: SettingsPage.allCases.filter { $0 != .home })
    func thePageShowsItsHeadline(page: SettingsPage) async throws {
        FontRegistry.registerBundledFonts()
        let dir = TestScratch.folder("mouthtype-page-heading")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let vocabulary = FileVocabulary(url: dir.appendingPathComponent("dictionary.json"))
        let model = SettingsModel(
            defaults: TestDefaults.make("PageHeading"), spellings: SpellingEditor(store: vocabulary),
            spellingSuggestions: SpellingSuggestionsModel(vocabulary: vocabulary, dismissedURL: dir.appendingPathComponent("dismissed.json")),
            phrases: PhraseEditor(store: FilePhrases(url: dir.appendingPathComponent("phrases.json"))))
        model.page = page
        let titles = Titles()
        let content = SettingsView(model: model, actions: SettingsActions(), solid: true, favicons: SettingsRender.favicons)
            .onPreferenceChange(DesignPageTitles.self) { titles.shown = $0 }
        let (view, window) = SettingsRender.host(content, dark: false, size: SettingsTheme.windowSize)
        #expect(
            await awaitCondition {
                view.layoutSubtreeIfNeeded(); return !titles.shown.isEmpty
            })
        #expect(!window.isVisible)
        #expect(titles.shown == [page.headline], "\(page.rawValue) shows \(titles.shown)")
    }
}
