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

    @Test func ownLettersPickBetweenUnnamedCandidates() {
        // Unconstrained, this Latvian text reads as Croatian.
        let latvian = Self.unnamed[1].1
        #expect(detect(latvian, [.english, .latvian, .lithuanian]) == .latvian)
        #expect(detect(latvian, [.english, .lithuanian, .latvian]) == .latvian)
    }

    private func take(_ text: String, _ candidates: [DictationLanguage], engine: DictationLanguage?) -> DictationLanguage {
        LanguageResolver(detector: NLLanguageDetector()).resolve(.auto(candidates: candidates), text: text, engine: engine)
    }

    @Test(arguments: [
        (DictationLanguage.japanese, "今日の standup meeting は skip します"), (.korean, "Datadog APM trace 확인해 주세요"),
        (.chinese, "我们明天 review 一下 design doc"), (.hindi, "इस pull request को merge कर दो"),
        (.arabic, "ابعت لي الـ GitHub Actions workflow log"), (.hebrew, "תעשה merge ל-pull request ותעשה deploy"),
        (.tamil, "இந்த pull request merge பண்ணுங்க"), (.russian, "Задеплой pull request на staging"),
        (.greek, "Κάνε merge το pull request και μετά deploy"),
    ])
    func mixedTextIsNotReadAsEnglish(language: DictationLanguage, text: String) {
        for candidates in [[.english, language], [language, .english]] {
            #expect(take(text, candidates, engine: language) == language)
            #expect(take(text, candidates, engine: .english) == language)
        }
    }

    /// One Korean word in four is the same share as one name in four, so only the engine's answer settles it.
    @Test func oneWordInAnotherScriptNeedsTheEngine() {
        let text = "Kubernetes pod restart 해주세요"
        #expect(take(text, [.english, .korean], engine: .korean) == .korean)
        #expect(take(text, [.english, .korean], engine: .english) == .english)
    }

    @Test(arguments: ["Restart the Kubernetes pod", "Check Datadog APM traces"])
    func shortEnglishIsNotUnnamedByElimination(text: String) {
        for other in [DictationLanguage.lithuanian, .malay] {
            #expect(take(text, [.english, other], engine: .english) == .english)
            #expect(take(text, [other, .english], engine: .english) == .english)
            #expect(take(text, [.english, other], engine: nil) == .english)
        }
    }

    @Test func aLookalikeDoesNotBeatTheEnginesUnnamedAnswer() {
        #expect(take(Self.unnamed[5].1, [.english, .malay, .indonesian], engine: .malay) == .malay)
        #expect(take(Self.unnamed[0].1, [.english, .estonian, .finnish, .japanese], engine: .estonian) == .estonian)
        #expect(take(Self.unnamed[3].1, [.english, .slovenian, .croatian, .japanese], engine: .slovenian) == .slovenian)
    }

    @Test(arguments: [
        ("Да", [DictationLanguage.russian, .english, .ukrainian]), ("Привет", [.russian, .english, .bulgarian]),
        ("Добрий день", [.ukrainian, .english, .russian]), ("Благодаря", [.bulgarian, .english, .russian]),
        ("了解", [.japanese, .english, .chinese]), ("確認", [.japanese, .english, .chinese]),
        ("明日", [.japanese, .english, .chinese]),
    ])
    func aShortTextInASharedScriptKeepsTheFirstLanguage(text: String, candidates: [DictationLanguage]) {
        #expect(detect(text, candidates) == candidates[0])
    }

    @Test(arguments: [
        ("200 μs", DictationLanguage.greek), ("Latency: 5 μs", .greek), ("Ask 佐藤さん about it", .japanese),
        ("Ping 田中さん today", .japanese), ("Ping Иван Петров now", .russian),
    ])
    func symbolsAndNamesDontNameALanguage(text: String, other: DictationLanguage) {
        for candidates in [[.english, other], [other, .english]] {
            #expect(take(text, candidates, engine: .english) == .english)
        }
        #expect(detect(text, [.english, other]) == .english)
    }

    @Test func aShortMixedSentenceIsStillJapanese() {
        #expect(take("明日 meeting ある", [.english, .japanese], engine: .english) == .japanese)
    }

    @Test(arguments: [
        "1 2 3 4 5 6 7 8 9 10", "Alice Bruno Carla Dmitri Elena Farid Grace Hiro Ingrid Jonas Kemal",
        "Kafka Zookeeper Redis Postgres Nginx Envoy Istio Consul Vault Nomad", "Meet Jürgen in Köln", "Ask Šárka to join",
        "Invite José and Chloè",
    ])
    func numbersAndNamesAreNotUnnamedByElimination(text: String) {
        for other in [DictationLanguage.lithuanian, .latvian, .estonian, .slovenian, .maltese] {
            #expect(take(text, [.english, other], engine: .english) == .english)
            #expect(take(text, [.english, other], engine: nil) == .english)
        }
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
