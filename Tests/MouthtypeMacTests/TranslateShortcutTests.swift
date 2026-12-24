import Carbon.HIToolbox
import CoreGraphics
import Foundation
import MouthtypeCore
import Testing

@testable import MouthtypeMac

@MainActor @Suite struct TranslateShortcutTests {
    private func makeDefaults() -> (UserDefaults, () -> Void) {
        let name = "translate-shortcut-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        return (defaults, { defaults.removePersistentDomain(forName: name) })
    }

    @Test func offOrNoLanguageRegistersNothing() {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }
        #expect(TranslateShortcut.current(defaults) == .off && TranslateShortcut.target(defaults) == nil)
        #expect(TranslateShortcut.registration(dictationShortcut: nil, in: defaults) == nil)
        TranslateShortcut.set(.controlOption, in: defaults)
        #expect(TranslateShortcut.registration(dictationShortcut: nil, in: defaults) == nil)
        TranslateShortcut.set(.off, in: defaults)
        TranslateShortcut.setTarget("fr", in: defaults)
        #expect(TranslateShortcut.registration(dictationShortcut: nil, in: defaults) == nil)
        TranslateShortcut.set(.controlOption, in: defaults)
        #expect(TranslateShortcut.registration(dictationShortcut: nil, in: defaults) == TranslateShortcut.shortcut(.controlOption))
    }

    @Test func theChoiceAndLanguagePersistThroughTheModel() {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }
        var changes = 0
        let model = SettingsModel(defaults: defaults, onTranslateShortcutChanged: { changes += 1 })
        model.setTranslateTarget("fr")
        model.setTranslateShortcut(.controlOptionCommand)
        #expect(changes == 2)
        let reloaded = SettingsModel(defaults: defaults)
        #expect(reloaded.translateTarget == "fr" && reloaded.translateShortcut == .controlOptionCommand)
        model.setTranslateTarget("")
        model.setTranslateShortcut(.off)
        #expect(defaults.object(forKey: TranslateShortcut.targetKey) == nil)
        #expect(defaults.object(forKey: TranslateShortcut.preferenceKey) == nil)
    }

    @Test func theToneAndTranslateShortcutsSeeEachOther() {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }
        ToneShortcut.set(.controlOption, tone: .formal, in: defaults)
        TranslateShortcut.set(.controlOption, in: defaults)
        #expect(
            TranslateShortcut.taken(dictationShortcut: nil, in: defaults).contains {
                $0.shortcut == ToneShortcut.shortcut(.controlOption, tone: .formal)
            })
        #expect(
            ToneShortcut.taken(excluding: .formal, dictationShortcut: nil, in: defaults).contains {
                $0.shortcut == TranslateShortcut.shortcut(.controlOption)
            })
    }

    @Test func voiceEditPasteLastAndCopyLastAreHeld() {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }
        VoiceEditShortcut.set(.controlOptionE, in: defaults)
        let held = TranslateShortcut.taken(dictationShortcut: nil, in: defaults).map(\.shortcut)
        #expect(held.contains(.pasteLast) && held.contains(.copyLast))
        #expect(held.contains(VoiceEditShortcut.controlOptionE.shortcut!))
        for choice in TranslateShortcut.Choice.allCases {
            if let combo = TranslateShortcut.shortcut(choice) { #expect(!held.contains(combo)) }
        }
    }

    @Test func theDictationShortcutIsRefusedByNameOrByItsModifiers() {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }
        TranslateShortcut.setTarget("fr", in: defaults)
        let main = DictationShortcut(
            keyCode: UInt16(kVK_ANSI_T), modifiers: CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue, keyName: "T")
        #expect(ShortcutSettings.save(main, in: defaults))
        let model = SettingsModel(defaults: defaults)
        model.setTranslateShortcut(.controlOption)
        #expect(model.translateShortcutNotice?.contains("dictation shortcut") == true)
        #expect(TranslateShortcut.current(defaults) == .off)
        model.setTranslateShortcut(.controlOptionCommand)
        #expect(model.translateShortcutNotice == nil)
        let held = DictationShortcut(keyCode: 58, modifiers: CGEventFlags.maskControl.rawValue, keyName: "Option")
        #expect(TranslateShortcut.conflict(.controlOption, dictationShortcut: held, in: defaults) != nil)
        TranslateShortcut.set(.controlOption, in: defaults)
        #expect(TranslateShortcut.registration(dictationShortcut: main, in: defaults) == nil)
    }

    @Test func theSettingsListIsSortedByNameAndHasOneRowPerName() {
        let choices = SettingsModel.translationChoices(
            ["fr-FR", "de", "fr", "en-GB"].map { Locale.Language(identifier: $0) }, locale: Locale(identifier: "en_US"))
        #expect(choices.map(\.value) == ["en-GB", "fr", "de"])
    }

    @Test func thePairsStateIsLookedUpForTheDictationLanguageAndSaidInWords() async {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }
        DictationLanguageSetting.setAutoDetectLanguages([.english], in: defaults)
        for (state, word) in [
            (TranslationPairState.installed, "Installed"), (.needsDownload, "Not installed"), (.unsupported, "Unsupported"),
        ] {
            let pair = TestCell("")
            let availability = TranslationAvailability(
                languages: { [Locale.Language(identifier: "fr")] },
                state: { source, target in
                    pair.value = source.minimalIdentifier + ">" + target.minimalIdentifier
                    return state
                })
            let model = SettingsModel(defaults: defaults, translationAvailability: availability)
            model.refresh()
            model.setTranslateTarget("fr")
            await model.loadTranslation()
            #expect(pair.value == "en>fr")
            #expect(model.translationState == state)
            #expect(model.translationStatusText.hasPrefix(word))
            #expect(model.translationLanguages.map(\.value) == ["fr"])
        }
    }
}
