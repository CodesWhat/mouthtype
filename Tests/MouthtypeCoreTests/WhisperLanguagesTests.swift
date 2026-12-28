import Foundation
import Testing

@testable import MouthtypeCore

@Suite struct WhisperLanguagesTests {
    @Test(arguments: [
        (DictationLanguage.arabic, "ar", "ar", "Arabic"), (.catalan, "ca", "ca", "Catalan"), (.chinese, "zh", "zh-Hans", "Chinese"),
        (.hebrew, "he", "he", "Hebrew"), (.indonesian, "id", "id", "Indonesian"), (.korean, "ko", "ko", "Korean"),
        (.malay, "ms", "ms", "Malay"), (.norwegian, "no", "nb", "Norwegian"), (.turkish, "tr", "tr", "Turkish"),
        (.vietnamese, "vi", "vi", "Vietnamese"),
    ])
    func codesInAndOut(language: DictationLanguage, code: String, apple: String, name: String) {
        #expect(language.code == code)
        #expect(DictationLanguage(code: code) == language)
        #expect(DictationLanguage(bareCode: code) == language)
        #expect(language.appleCode == apple)
        #expect(DictationLanguage(code: apple) == language)
        #expect(language.englishName == name)
        #expect(language.requiresWhisper)
        #expect(DictationLanguageRequest.explicit(language).speechEngineID == WhisperEngine.turboID)
        #expect(DictationLanguageRequest.auto(candidates: [.english, language]).speechEngineID == WhisperEngine.turboID)
        #expect(WhisperEngine.decodingLanguage(variant: WhisperEngine.turboVariant, request: .explicit(language)) == code)
    }

    @Test func otherSystemsCodes() {
        #expect(DictationLanguage(code: "nb-NO") == .norwegian)
        #expect(DictationLanguage(code: "zh-Hant-TW") == .chinese)
        #expect(DictationLanguage(code: "iw") == .hebrew)
        #expect(DictationLanguage(code: "in_ID") == .indonesian)
        #expect(DictationLanguage(code: "nn") == nil)
        #expect(DictationLanguage(code: "yue") == nil)
        #expect(DictationLanguage(code: "th") == nil)
        #expect(DictationLanguage(bareCode: "en-US") == nil)
        #expect(DictationLanguage.chinese.appleCodes == ["zh-Hans", "zh-Hant"])
    }

    @Test func turkishCapitalsKeepTheirDots() {
        let turkish = BlendStage(context: nil, language: .turkish)
        #expect(turkish.apply("istanbul güzel").text == "İstanbul güzel")
        let middle = BlendStage(context: InsertionContext(before: "ve "), language: .turkish)
        #expect(middle.apply("Işık geldi").text == "ışık geldi")
        #expect(BlendStage(context: nil, language: .catalan).apply("istiu").text == "Istiu")
    }

    @Test(arguments: ["。", "！", "？", "؟"])
    func aNewSentenceAfterAChineseOrArabicEndIsCapitalized(mark: String) {
        let out = BlendStage(context: InsertionContext(before: "x" + mark), language: .catalan).apply("bon dia")
        #expect(out.text == "Bon dia")
    }

    @Test func aChineseFullStopIsDroppedBeforeFollowingText() {
        let out = BlendStage(context: InsertionContext(before: nil, after: "的"), language: .chinese).apply("你好。")
        #expect(out.text == "你好")
    }

    @Test func noSpaceStaysBeforeArabicAndChineseMarks() {
        #expect(WhitespaceNormalizer().apply("مرحبا ، كيف الحال ؟") == "مرحبا، كيف الحال؟")
        #expect(WhitespaceNormalizer().apply("你好 。") == "你好。")
    }

    @Test func statsCountWordsInTextWithoutSpaces() {
        let chinese = "明天早上我要去市场买面包"
        #expect(TextMetrics.wordCount(chinese) == 1)
        #expect(TextMetrics.spokenWordCount(chinese) > 3)
        // Text with spaces counts as it always did.
        #expect(TextMetrics.spokenWordCount("e.g. a well-known case") == TextMetrics.wordCount("e.g. a well-known case"))
        #expect(TextMetrics.spokenWordCount("내일 아침에 시장에 갑니다") == 4)
    }
}
