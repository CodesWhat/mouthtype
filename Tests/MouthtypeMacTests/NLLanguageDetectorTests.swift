import MouthtypeCore
import Testing

@testable import MouthtypeMac

/// The real `NLLanguageRecognizer`, on the languages it has no model for.
@Suite struct NLLanguageDetectorTests {
    static let unnamed: [(DictationLanguage, String)] = [
        (.estonian, "Ma lähen homme hommikul turule ja ostan leiba, piima ning mõned õunad kogu perele."),
        (.latvian, "Rīt no rīta es došos uz tirgu un nopirkšu maizi, pienu un dažus ābolus visai ģimenei."),
        (.lithuanian, "Rytoj ryte eisiu į turgų ir nupirksiu duonos, pieno bei keletą obuolių visai šeimai."),
        (.slovenian, "Jutri zjutraj bom šel na tržnico in kupil kruh, mleko ter nekaj jabolk za vso družino."),
        (.maltese, "Għada filgħodu se mmur is-suq u nixtri l-ħobż, il-ħalib u ftit tuffieħ għall-familja kollha."),
        (.malay, "Esok pagi saya akan pergi ke pasar dan membeli roti, susu serta beberapa biji epal untuk seisi keluarga."),
    ]
    private let english = "Tomorrow morning I am going to the market to buy bread, milk and a few apples for the whole family."

    private func detect(_ text: String, _ candidates: [DictationLanguage]) -> DictationLanguage {
        LanguageResolver(detector: NLLanguageDetector()).detect(text, candidates: candidates)
    }

    @Test func theLanguagesAppleCantName() {
        let cannot = Set(DictationLanguage.allCases).subtracting(NLLanguageDetector.nameable)
        #expect(cannot == Set(Self.unnamed.map(\.0)))
    }

    @Test(arguments: unnamed)
    func aLanguageAppleCantNameIsNotReadAsEnglish(language: DictationLanguage, text: String) {
        #expect(detect(text, [.english, language]) == language)
        #expect(detect(text, [language, .english]) == language)
        #expect(detect(english, [.english, language]) == .english)
        #expect(detect(english, [language, .english]) == .english)
    }

    @Test func shortEnglishStaysEnglish() {
        for text in ["Send the report", "Let's ship it", "Call John Smith tomorrow"] {
            #expect(detect(text, [.english, .lithuanian]) == .english)
            #expect(detect(text, [.lithuanian, .english]) == .english)
        }
    }

    @Test func englishStaysEnglishBesideChinese() {
        #expect(detect(english, [.english, .chinese]) == .english)
        #expect(detect(english, [.chinese, .english]) == .english)
    }

    @Test func aNameableCandidateStillWinsBesideOne() {
        let german = "Morgen früh gehe ich auf den Markt und kaufe Brot, Milch und ein paar Äpfel für die ganze Familie."
        #expect(detect(german, [.english, .lithuanian, .german]) == .german)
    }

    @Test func anAnswerThatIsNoCandidateGoesToTheFirstUnnamed() {
        // Unconstrained, this Latvian text reads as Croatian.
        let latvian = Self.unnamed[1].1
        #expect(detect(latvian, [.english, .latvian, .lithuanian]) == .latvian)
        #expect(detect(latvian, [.english, .lithuanian, .latvian]) == .lithuanian)
    }

    @Test func theEnginesUnnamedAnswerPicksBetweenUnnamedCandidates() {
        let resolver = LanguageResolver(detector: NLLanguageDetector())
        let auto = DictationLanguageRequest.auto(candidates: [.english, .lithuanian, .latvian])
        #expect(resolver.resolve(auto, text: Self.unnamed[1].1, engine: .latvian) == .latvian)
        #expect(resolver.resolve(auto, text: Self.unnamed[1].1, engine: .english) == .lithuanian)
    }

    @Test func anUnsureCandidateGoesToTheFirstUnnamed() {
        // Unconstrained, this reads as French at about 0.13, under the threshold.
        #expect(detect("53 m. Cuomo", [.english, .french, .lithuanian]) == .lithuanian)
        #expect(detect("53 m. Cuomo", [.french, .english, .lithuanian]) == .lithuanian)
    }

    @Test func nameableCandidatesAreHeldToTheList() {
        // Nothing unnamed, so the recognizer stays constrained and Lithuanian text still has to be one of the two.
        #expect(NLLanguageDetector().hypotheses(for: Self.unnamed[2].1, among: [.english, .german]).first?.language != .lithuanian)
        #expect(NLLanguageDetector().hypotheses(for: english, among: []).isEmpty)
    }

    @Test(arguments: [
        (DictationLanguage.chinese, "明天早上我要去市场买面包、牛奶和几个苹果给全家人。"),
        (.chinese, "明天早上我要去市場買麵包、牛奶和幾個蘋果給全家人。"),
        (.norwegian, "I morgen tidlig går jeg på markedet og kjøper brød, melk og noen epler til hele familien."),
    ])
    func appleNamesComeBackAsTheListedLanguage(language: DictationLanguage, text: String) {
        #expect(detect(text, [.english, language]) == language)
        #expect(detect(text, [.english, language, .lithuanian]) == language)
    }
}
