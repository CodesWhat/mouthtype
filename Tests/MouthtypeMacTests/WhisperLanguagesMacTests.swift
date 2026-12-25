import Foundation
import MouthtypeCore
import MouthtypeTestSupport
import Testing

@testable import MouthtypeMac

private let added: [DictationLanguage] = [
    .arabic, .catalan, .chinese, .hebrew, .indonesian, .korean, .malay, .norwegian, .turkish, .vietnamese,
]

@MainActor private struct Keyboard: KeyboardInputSourceReading {
    var codes: [String]
    func languages() -> [String] { codes }
}

@MainActor
@Suite struct WhisperLanguagesMacTests {
    @Test func thePickerLabelsEveryNewLanguageAsBeta() {
        let labels = Dictionary(uniqueKeysWithValues: DictationLanguageSetting.pickerChoices.map { ($0.value, $0.label) })
        for language in added { #expect(labels[language.code] == "\(language.englishName) (Beta)") }
        #expect(labels["zh"] == "Chinese (Beta)")
        #expect(labels["no"] == "Norwegian (Beta)")
        for language in added { #expect(DictationLanguageSetting(pickerValue: language.code) == .explicit(language)) }
    }

    @Test func norwegianHasOneNameEverywhere() {
        let choices = SettingsModel.translationChoices(
            [Locale.Language(identifier: "nb")], locale: Locale(identifier: "en"))
        #expect(choices.map(\.label) == ["Norwegian"])
        #expect(LanguageMenuSection.title(for: .explicit(.norwegian)) == "Norwegian")
    }

    /// Apple says "nb" where the app says "no", so the two have to be read as one language.
    @Test func norwegianIsNotTranslatedIntoNorwegian() {
        let defaults = TestDefaults.make("mouthtype.whisper-languages.tests")
        DictationLanguageSetting.set(.explicit(.norwegian), in: defaults)
        TranslateShortcut.setTarget("nb", in: defaults)
        #expect(SettingsModel(defaults: defaults).translationSources.isEmpty)
    }

    @Test func macAndKeyboardCodesReachTheListedLanguage() {
        #expect(
            DictationLanguageSetting.macCandidates(preferredLanguages: ["nb-NO", "zh-Hant-TW", "iw", "in-ID", "nn-NO", "yue-HK"])
                == [.norwegian, .chinese, .hebrew, .indonesian, .english])
        for (code, language) in [("nb", DictationLanguage.norwegian), ("zh-Hans", .chinese), ("he", .hebrew), ("ko", .korean), ("ar", .arabic)] {
            #expect(KeyboardLanguageMatcher(isEnabled: { true }, reader: Keyboard(codes: [code])).language() == language)
        }
    }

    @Test func savedSettingsFromBeforeLoadUnchanged() {
        let defaults = TestDefaults.make("mouthtype.whisper-languages.tests")
        defaults.set("auto", forKey: DictationLanguageSetting.key)
        defaults.set(["de", "en", "ja"], forKey: DictationLanguageSetting.autoDetectKey)
        DictationLanguageSetting.seedAutoDetectLanguages(defaults, preferredLanguages: ["zh-Hans", "ko"])
        #expect(DictationLanguageSetting.load(defaults) == .auto)
        #expect(DictationLanguageSetting.candidates(preferredLanguages: ["zh-Hans"], defaults: defaults) == [.german, .english, .japanese])
        defaults.set("lt", forKey: DictationLanguageSetting.key)
        #expect(DictationLanguageSetting.load(defaults) == .explicit(.lithuanian))
    }

    @Test(arguments: [
        ("مرحبا", "بكم"), ("שלום", "לכולם"), ("안녕하세요", "여러분"),
    ])
    func spacedScriptsGetASpace(before: String, text: String) {
        #expect(Spacing.spaced(text, before: .character(before.last!)) == " " + text)
    }

    @Test func chineseAndArabicPunctuationTakeNoSpace() {
        #expect(Spacing.spaced("你好", before: .character("好")) == "你好")
        #expect(Spacing.spaced("你好", before: .character("。")) == "你好")
        #expect(Spacing.spaced("，然后", before: .character("a")) == "，然后")
        for mark in ["،", "؛", "؟"] { #expect(Spacing.spaced(mark, before: .character("ا")) == mark) }
    }
}
