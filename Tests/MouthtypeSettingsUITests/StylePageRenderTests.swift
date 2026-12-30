import AppKit
import MouthtypeTestSupport
import SwiftUI
import Testing
import MouthtypeCore
@testable import MouthtypeMac

@MainActor private final class StyleStubCleaner: CleanupModelManaging {
    var state = CleanerState.ready(loadSeconds: 1)
    let modelName = "Fast cleanup"
    let downloadSizeMB = 600
    func startDownload() {}
    func cancelDownload() {}
    nonisolated func recordingStarted() {}
    func readiness(waitingUpTo limit: Duration) async -> SmartCleanerInfo? { nil }
    func run(_ request: SmartCleanupRequest) async -> SmartCleanupResult { fatalError("Rendering does not run cleanup") }
}

@MainActor @Suite(.serialized) struct StylePageRenderTests {
    private func makeModel(rules: Bool = true) throws -> (SettingsModel, UserDefaults) {
        let name = TestDefaults.name("StylePageRender")
        let defaults = try #require(TestDefaults.suite(name))
        FontRegistry.registerBundledFonts()
        let model = SettingsModel(defaults: defaults)
        if rules {
            model.addContextSite(.personal, domain: "web.whatsapp.com")
            model.setContextLevel(.other, .basic)
            model.setAppStyle(bundleID: "com.apple.Terminal", appName: "Terminal", tone: .veryCasual)
            model.setAppStyle(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", tone: .formal)
        }
        return (model, defaults)
    }

    private let actions = SettingsActions(cleaner: StyleStubCleaner())
    private let size = NSSize(width: 900, height: 1500)

    private func page(_ model: SettingsModel, _ tab: StyleTab) -> some View {
        StylePage(model: model, actions: actions, initialTab: tab)
    }

    @Test(arguments: [false, true])
    func everyTabRendersInLightAndDark(dark: Bool) throws {
        let (model, _) = try makeModel()
        for tab in StyleTab.allCases {
            let bitmap = try SettingsRender.render(page(model, tab), dark: dark, size: size)
            #expect(bitmap.pixelsWide >= Int(size.width))
            try SettingsRender.save(bitmap, name: "style-\(StyleTabBar.slug(tab))-\(dark ? "dark" : "light")")
        }
    }

    @Test func styleRendersInsideTheWindowAtMinimumSize() throws {
        let (model, _) = try makeModel()
        model.page = .style
        let bitmap = try SettingsRender.render(model: model, actions: actions, dark: false, size: SettingsTheme.minimumSize)
        #expect(bitmap.pixelsWide >= 860)
        try SettingsRender.save(bitmap, name: "style-window-minimum")
    }

    @Test func tonePickMovesTheContextAndOtherFollowsTheDefaultTone() throws {
        let (model, defaults) = try makeModel(rules: false)
        #expect(model.appStyles.contexts.tone(.personal) == .casual)
        model.setContextTone(.personal, .veryCasual)
        #expect(model.appStyles.contexts.tone(.personal) == .veryCasual)
        #expect(model.appStyles.resolve(bundleID: "com.apple.MobileSMS", fallback: .formal) == StylePreset.veryCasual.options)
        model.setContextTone(.other, .casual)
        #expect(model.cleanup.style == StylePreset.casual.options)
        #expect(try AppCleanupStyles.load(defaults).resolve(bundleID: "com.apple.Terminal", fallback: model.cleanup.style) == StylePreset.casual.options)
    }

    @Test(arguments: [false, true])
    func aSavedCustomToneKeepsItsTextUntilAPresetIsPicked(excited: Bool) throws {
        let defaults = TestDefaults.make("SavedCustomTone")
        let saved = StyleOptions(capitalisation: .lowercase, endingPunctuation: .keep, excited: excited)
        var cleanup = CleanupSettings()
        cleanup.style = saved
        cleanup.save(to: defaults)

        let model = SettingsModel(defaults: defaults)
        #expect(model.cleanup.style == saved && model.cleanup.style.preset == nil)
        model.setFillers(false)
        #expect(CleanupSettings.load(defaults).style == saved)
        let text = "What the hell happened."
        let result = TextPipeline().run(TextPipelineInput(text: text, options: model.cleanup.pipelineOptions))
        #expect(result.text == (excited ? "what the hell happened!" : "what the hell happened."))

        model.setContextTone(.other, .formal)
        #expect(CleanupSettings.load(defaults).style == .formal)
        #expect(TextPipeline().run(TextPipelineInput(text: text, options: model.cleanup.pipelineOptions)).text == "What happened.")
    }

    @Test func addingAndRemovingMembersPersists() throws {
        let (model, defaults) = try makeModel(rules: false)
        model.addContextSite(.email, domain: "fastmail.com")
        model.addContextApp(.email, bundleID: "com.readdle.smartemail-Mac", appName: "Spark")
        #expect(try AppCleanupStyles.load(defaults).contexts.context(host: "fastmail.com") == .email)
        let spark = try #require(StyleRows.rows(for: .email, in: model.appStyles, installed: { _ in true }).first { $0.member.name == "Spark" })
        model.removeContextMember(spark.member, from: .email)
        model.addContextSite(.email, domain: "not a domain")
        #expect(model.appStylesError != nil)
        model.refresh()
        #expect(StyleRows.rows(for: .email, in: model.appStyles, installed: { _ in true }).map(\.member.name) == ["Mail", "Outlook", "mail.google.com", "outlook.office.com", "fastmail.com"])
    }

    @Test func existingToneRuleIsReplacedByTheListYouAddItToButALevelRuleStays() throws {
        let (model, _) = try makeModel(rules: false)
        model.setAppStyle(bundleID: "org.example.Chat", appName: "Chat", tone: .formal)
        model.addContextApp(.personal, bundleID: "org.example.Chat", appName: "Chat")
        #expect(model.appStyles.entries.isEmpty)
        #expect(model.appStyles.resolve(bundleID: "org.example.Chat", fallback: .formal) == StylePreset.casual.options)
        model.setAppCleanupLevel(bundleID: "org.example.Chat", appName: "Chat", level: .basic)
        model.addContextApp(.work, bundleID: "org.example.Chat", appName: "Chat")
        #expect(model.appStyles.resolveLevel(bundleID: "org.example.Chat") == .basic)
    }

    @Test func writingSwitchesLiveOnAdvancedAndNotOnStyle() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let settings = root.appendingPathComponent("Sources/MouthtypeMac/Settings")
        let advanced = try ["SettingsAdvancedPage", "SettingsSearch"]
            .map { try String(contentsOf: settings.appendingPathComponent("\($0).swift"), encoding: .utf8) }.joined()
        for title in [
            "Remove fillers", "Spoken commands and lists", "Format numbers",
            "Learn from my corrections", "Edit dictionary file…",
        ] {
            #expect(advanced.contains("\"\(title)\""), "missing \(title)")
        }
        #expect(advanced.contains("PasteSettings.supportedTerminals"))
        for file in ["StylePage", "StyleCleanupTab", "StyleRows", "SettingsWritingPage"] {
            let style = try String(contentsOf: settings.appendingPathComponent("\(file).swift"), encoding: .utf8)
            #expect(!style.contains("setFillers") && !style.contains("setLearnCorrections") && !style.contains("setChunks"), "\(file) still holds an Advanced switch")
        }
    }

    /// The translate rows, with the Download button showing. The lookup is a fake, never the framework.
    @Test(arguments: [false, true])
    func theTranslateRowsOfferADownloadWhenTheLanguageIsMissing(dark: Bool) async throws {
        let name = TestDefaults.name("StylePageRender")
        let defaults = try #require(TestDefaults.suite(name))
        FontRegistry.registerBundledFonts()
        DictationLanguageSetting.setAutoDetectLanguages([.english], in: defaults)
        let model = SettingsModel(
            defaults: defaults,
            translationAvailability: TranslationAvailability(
                languages: { [Locale.Language(identifier: "fr")] }, state: { _, _ in .needsDownload }))
        model.refresh()
        model.setTranslateTarget("fr")
        model.setTranslateShortcut(.controlOption)
        await model.loadTranslation()
        #expect(model.translationState == .needsDownload)
        let bitmap = try SettingsRender.render(page(model, .cleanup), dark: dark, size: size)
        #expect(bitmap.pixelsWide >= Int(size.width))
        try SettingsRender.save(bitmap, name: "style-translate-\(dark ? "dark" : "light")")
    }

    /// Auto with one detectable language missing: the row names it and offers Download. The lookup is a fake.
    @Test(arguments: [false, true])
    func theTranslateRowNamesTheLanguageAutoIsMissing(dark: Bool) async throws {
        let name = TestDefaults.name("StylePageRender")
        let defaults = try #require(TestDefaults.suite(name))
        FontRegistry.registerBundledFonts()
        DictationLanguageSetting.setAutoDetectLanguages([.english, .german], in: defaults)
        let model = SettingsModel(
            defaults: defaults,
            translationAvailability: TranslationAvailability(
                languages: { [Locale.Language(identifier: "fr")] },
                state: { source, _ in source.languageCode == "de" ? .needsDownload : .installed }))
        model.refresh()
        model.setTranslateTarget("fr")
        model.setTranslateShortcut(.controlOption)
        await model.loadTranslation()
        #expect(model.translationStatusText.hasSuffix("from German."))
        let bitmap = try SettingsRender.render(page(model, .cleanup), dark: dark, size: size)
        #expect(bitmap.pixelsWide >= Int(size.width))
        try SettingsRender.save(bitmap, name: "auto-translate-\(dark ? "dark" : "light")")
    }

    @Test func nothingOnThePageIsTruncated() throws {
        let (model, _) = try makeModel()
        for tab in StyleTab.allCases {
            let (view, _) = SettingsRender.host(page(model, tab), dark: false, size: NSSize(width: 640, height: 1500))
            var clipped: [String] = []
            func descend(_ v: NSView) -> [NSView] { v.subviews + v.subviews.flatMap(descend) }
            for field in descend(view).compactMap({ $0 as? NSTextField }) where !field.isEditable && field.bounds.width > 0 && !field.stringValue.isEmpty {
                let needed = field.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: field.bounds.width, height: .greatestFiniteMagnitude)).height ?? 0
                if needed > field.bounds.height + 2 { clipped.append(field.stringValue) }
            }
            #expect(clipped.isEmpty, "\(tab.title): \(clipped)")
        }
    }
}
