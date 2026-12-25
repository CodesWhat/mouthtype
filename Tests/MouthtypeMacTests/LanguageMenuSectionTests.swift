import AppKit
import MouthtypeCore
import MouthtypeTestSupport
import Testing
@testable import MouthtypeMac

@MainActor @Suite struct LanguageMenuSectionTests {
    private func makeDefaults() -> UserDefaults {
        let name = TestDefaults.name("LanguageMenuSectionTests")
        let defaults = TestDefaults.suite(name)!
        return defaults
    }

    @Test func listsAutoDetectAndCandidatesAndChecksTheSavedSetting() throws {
        let defaults = makeDefaults()
        let section = LanguageMenuSection(
            current: { DictationLanguageSetting.load(defaults) },
            candidates: { [.german, .english] },
            select: { DictationLanguageSetting.set($0, in: defaults) },
            isBusy: { false }, openSettings: {})
        let menu = try #require(section.items.first?.submenu)
        #expect(menu.items.filter { !$0.isSeparatorItem }.map(\.title) == ["Auto-detect", "German", "English", "More Languages\u{2026}"])
        #expect(menu.items.first { $0.state == .on }?.title == "Auto-detect")

        DictationLanguageSetting.set(.explicit(.german), in: defaults)
        section.refresh()
        #expect(menu.items.filter { $0.state == .on }.map(\.title) == ["German"])
    }

    @Test func anExplicitChoiceOutsideTheCandidatesStillAppearsChecked() throws {
        let defaults = makeDefaults()
        DictationLanguageSetting.set(.explicit(.japanese), in: defaults)
        let section = LanguageMenuSection(
            current: { DictationLanguageSetting.load(defaults) }, candidates: { [.english] },
            select: { _ in }, isBusy: { false }, openSettings: {})
        let menu = try #require(section.items.first?.submenu)
        #expect(menu.items.filter { $0.state == .on }.map(\.title) == ["Japanese"])
    }

    @Test func choosingAnItemCallsTheSameSetterAsSettings() throws {
        let defaults = makeDefaults()
        let model = SettingsModel(defaults: defaults)
        let section = LanguageMenuSection(
            current: { DictationLanguageSetting.load(defaults) }, candidates: { [.english, .german] },
            select: { model.setDictationLanguage($0) }, isBusy: { false }, openSettings: {})
        let menu = try #require(section.items.first?.submenu)
        let german = try #require(menu.items.first { $0.title == "German" })
        _ = german.target?.perform(german.action, with: german)
        #expect(model.dictationLanguage == .explicit(.german))
        #expect(DictationLanguageSetting.load(defaults) == .explicit(.german))
        #expect(menu.items.filter { $0.state == .on }.map(\.title) == ["German"])
    }

    @Test func itemsAreDisabledWhileBusyAndMoreLanguagesOpensSettings() throws {
        let defaults = makeDefaults()
        let busy = true
        var opened = 0
        var picked = 0
        let section = LanguageMenuSection(
            current: { DictationLanguageSetting.load(defaults) }, candidates: { [.english, .german] },
            select: { _ in picked += 1 }, isBusy: { busy }, openSettings: { opened += 1 })
        let menu = try #require(section.items.first?.submenu)
        let languageItems = menu.items.filter { $0.title != "More Languages\u{2026}" && !$0.isSeparatorItem }
        menu.delegate?.menuNeedsUpdate?(menu)
        #expect(!languageItems.isEmpty && languageItems.allSatisfy { !$0.isEnabled })
        let german = try #require(languageItems.first { $0.title == "German" })
        _ = german.target?.perform(german.action, with: german)
        #expect(picked == 0)

        #expect(menu.items.filter { !$0.isSeparatorItem }.allSatisfy { !$0.isEnabled })
        let blocked = try #require(menu.items.first { $0.title == "More Languages\u{2026}" })
        _ = blocked.target?.perform(blocked.action, with: blocked)
        #expect(opened == 0)

    }

    @Test func itemsAreEnabledWhenIdleAndMoreLanguagesOpensSettings() throws {
        let defaults = makeDefaults()
        var opened = 0
        let section = LanguageMenuSection(
            current: { DictationLanguageSetting.load(defaults) }, candidates: { [.english, .german] },
            select: { _ in }, isBusy: { false }, openSettings: { opened += 1 })
        let menu = try #require(section.items.first?.submenu)
        menu.delegate?.menuNeedsUpdate?(menu)
        #expect(menu.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.isEnabled })
        let more = try #require(menu.items.first { $0.title == "More Languages\u{2026}" })
        _ = more.target?.perform(more.action, with: more)
        #expect(opened == 1)
    }

    @Test func aTakeStartingAfterTheMenuWasBuiltDisablesItOnTheNextUpdate() throws {
        let defaults = makeDefaults()
        let busy = Captured(false)
        let section = LanguageMenuSection(
            current: { DictationLanguageSetting.load(defaults) }, candidates: { [.english] },
            select: { _ in }, isBusy: { busy.value }, openSettings: {})
        let menu = try #require(section.items.first?.submenu)
        busy.value = true
        menu.delegate?.menuNeedsUpdate?(menu)
        #expect(menu.items.filter { !$0.isSeparatorItem }.allSatisfy { !$0.isEnabled })
    }
}
