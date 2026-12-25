import Foundation
import Testing

@testable import MouthtypeCore

@Suite struct LanguageDetectionTests {
    private struct Stub: LanguageDetector {
        var answer: [(language: DictationLanguage, confidence: Double)]

        func hypotheses(for text: String, among candidates: [DictationLanguage]) -> [(language: DictationLanguage, confidence: Double)] {
            answer
        }
    }

    private let sentence = "das ist ein ganz normaler Satz"

    private func resolver(_ answer: [(language: DictationLanguage, confidence: Double)]) -> LanguageResolver {
        LanguageResolver(detector: Stub(answer: answer))
    }

    @Test func textWithoutSpacesCountsItsSegmentedWords() {
        let japanese = "設定を変更するには「new line」を入力してください。"
        #expect(TextMetrics.wordCount(japanese) < 3)
        #expect(TextMetrics.segmentedWordCount(japanese) >= 3)
        #expect(resolver([(.japanese, 0.9)]).detect(japanese, candidates: [.english, .japanese]) == .japanese)
        #expect(TextMetrics.segmentedWordCount("um hello") == 2)
    }

    @Test func aConfidentCandidateWins() {
        #expect(resolver([(.german, 0.9)]).detect(sentence, candidates: [.english, .german]) == .german)
    }

    @Test func lowConfidenceFallsBackToTheFirstCandidate() {
        #expect(resolver([(.german, 0.3)]).detect(sentence, candidates: [.english, .german]) == .english)
        #expect(resolver([(.german, 0.3)]).detect(sentence, candidates: [.german, .english]) == .german)
    }

    @Test func confidenceAtTheThresholdIsAccepted() {
        #expect(resolver([(.german, LanguageResolver.defaultConfidence)]).detect(sentence, candidates: [.english, .german]) == .german)
    }

    @Test func shortTakesFallBackWithoutAskingTheDetector() {
        #expect(resolver([(.german, 0.99)]).detect("guten Tag", candidates: [.english, .german]) == .english)
    }

    @Test func aLanguageOutsideTheCandidatesIsIgnored() {
        #expect(resolver([(.french, 0.99)]).detect(sentence, candidates: [.english, .german]) == .english)
    }

    @Test func noHypothesesFallBack() {
        #expect(resolver([]).detect(sentence, candidates: [.english, .german]) == .english)
    }

    @Test func oneCandidateSkipsDetection() {
        #expect(resolver([(.german, 0.99)]).detect(sentence, candidates: [.english]) == .english)
        #expect(resolver([(.german, 0.99)]).detect(sentence, candidates: []) == .english)
    }

    private let long = "das ist ein ganz normaler Satz mit genug Wörtern darin"

    @Test func fromEightWordsConfidentTextBeatsTheEnginesAnswer() {
        let auto = DictationLanguageRequest.auto(candidates: [.english, .german])
        #expect(resolver([(.german, 0.9)]).resolve(auto, text: long, engine: .english) == .german)
    }

    @Test func underEightWordsTheEnginesAnswerBeatsTheText() {
        let auto = DictationLanguageRequest.auto(candidates: [.english, .german])
        #expect(resolver([(.german, 0.9)]).resolve(auto, text: sentence, engine: .english) == .english)
    }

    @Test func aShortTakeKeepsTheEnginesAnswer() {
        let auto = DictationLanguageRequest.auto(candidates: [.english, .japanese])
        #expect(resolver([(.english, 0.99)]).resolve(auto, text: "はい", engine: .japanese) == .japanese)
    }

    @Test func unsureTextTakesTheEnginesAnswerThenThePrimaryLanguage() {
        let auto = DictationLanguageRequest.auto(candidates: [.english, .german])
        #expect(resolver([(.english, 0.3)]).resolve(auto, text: sentence, engine: .german) == .german)
        #expect(resolver([(.german, 0.3)]).resolve(auto, text: sentence, engine: nil) == .english)
        #expect(resolver([(.german, 0.9)]).resolve(auto, text: sentence, engine: nil) == .german)
    }

    /// Can't name Lithuanian, Latvian or Malay. Held to a list it answers `read`, and without one `free`.
    private struct UnnamedStub: LanguageDetector {
        var read: DictationLanguage = .english
        var free: (language: DictationLanguage, confidence: Double)?
        func hypotheses(for text: String, among candidates: [DictationLanguage]) -> [(language: DictationLanguage, confidence: Double)] {
            candidates.contains(read) ? [(read, 1)] : []
        }
        func bestGuess(for text: String) -> (language: DictationLanguage, confidence: Double)? { free }
        func canName(_ language: DictationLanguage) -> Bool { ![.lithuanian, .latvian, .malay].contains(language) }
    }

    private func settle(
        _ text: String, _ candidates: [DictationLanguage], engine: DictationLanguage?, _ detector: UnnamedStub = UnnamedStub()
    ) -> DictationLanguage {
        LanguageResolver(detector: detector).resolve(.auto(candidates: candidates), text: text, engine: engine)
    }

    @Test func theScriptBeatsTheRecognizer() {
        let mixed = "इस pull request को merge कर दो"
        #expect(settle(mixed, [.english, .hindi], engine: .hindi) == .hindi)
        #expect(settle(mixed, [.english, .hindi], engine: .english) == .hindi)
        #expect(settle(mixed, [.english, .hindi], engine: nil) == .hindi)
        // Too short for the recognizer, but the letters are enough.
        #expect(settle("Да", [.english, .russian], engine: nil) == .russian)
    }

    @Test func numbersDontOutvoteTheScript() {
        #expect(settle("11:35 बजे", [.english, .hindi], engine: nil) == .hindi)
        #expect(settle("15 августа 1940", [.english, .russian], engine: nil) == .russian)
    }

    @Test func aGuessBetweenLanguagesSharingAScriptHasToBeConfidentAndLongEnough() {
        let auto: [DictationLanguage] = [.russian, .english, .bulgarian]
        let bulgarian = UnnamedStub(read: .bulgarian)
        #expect(settle("Привет", auto, engine: nil, bulgarian) == .russian)
        #expect(settle("до скорой встречи", auto, engine: nil, bulgarian) == .bulgarian)
        #expect(settle("Привіт", [.russian, .english, .ukrainian], engine: nil) == .ukrainian)
    }

    @Test func oneGreekLetterIsASymbolUnlessItsAnArticle() {
        #expect(settle("Δ 5", [.english, .greek], engine: nil) == .english)
        #expect(settle("Ο server", [.english, .greek], engine: nil) == .greek)
    }

    @Test func aLetterANamedCandidateWritesTooSaysNothing() {
        let finnish = UnnamedStub(read: .finnish)
        #expect(settle("kuvernööri Arnold puhuu", [.english, .estonian, .finnish], engine: nil, finnish) == .finnish)
    }

    @Test func latinTextIsNeverInANonLatinLanguageListedFirst() {
        #expect(settle("Del Potro had", [.japanese, .croatian, .english], engine: nil) == .english)
    }

    @Test(arguments: [DictationLanguage.russian, .japanese])
    func longLatinTextWithOneLatinCandidateIsThatLanguage(other: DictationLanguage) {
        let long = "We shipped the new dashboard and the alerts look fine so far"
        // A recognizer with no answer here, so only the list and the engine can decide.
        let silent = UnnamedStub(read: .german)
        for candidates in [[.english, other], [other, .english]] {
            #expect(settle(long, candidates, engine: other, silent) == .english)
            #expect(settle(long, candidates, engine: .english, silent) == .english)
            #expect(settle(long, candidates, engine: nil, silent) == .english)
            // A short take, or one with no letters, keeps the engine's answer.
            #expect(settle("We shipped the new dashboard", candidates, engine: other, silent) == other)
            #expect(settle("1 2 3 4 5 6 7 8 9", candidates, engine: other, silent) == other)
        }
    }

    @Test func kanaMeansJapaneseAndHanAloneAsksTheRecognizer() {
        let chinese = UnnamedStub(read: .chinese)
        #expect(settle("この設定を review して", [.chinese, .english, .japanese], engine: nil, chinese) == .japanese)
        #expect(settle("我们明天 review 一下", [.japanese, .english, .chinese], engine: nil, chinese) == .chinese)
    }

    @Test(arguments: [
        ("Meeting with 田中 tomorrow", DictationLanguage.japanese), ("Ask 佐藤さん about the deploy", .japanese),
        ("Call Дмитрий after lunch", .russian),
    ])
    func aForeignNameLeavesAnEnglishSentenceEnglish(text: String, other: DictationLanguage) {
        for candidates in [[.english, other], [other, .english]] {
            #expect(settle(text, candidates, engine: .english) == .english)
            #expect(settle(text, candidates, engine: nil) == .english)
        }
    }

    @Test func anEngineAnswerTheRecognizerCantNameIsKeptUnlessTheTextIsPlainlyEnglish() {
        let lookalike = UnnamedStub(read: .indonesian, free: (.indonesian, 1))
        #expect(settle(long, [.english, .malay, .indonesian], engine: .malay, lookalike) == .malay)
        #expect(settle(long, [.english, .malay], engine: .malay, UnnamedStub(free: (.english, 0.9))) == .malay)
        #expect(settle(long, [.english, .malay], engine: .malay, UnnamedStub(free: (.english, 0.95))) == .english)
        // Its own letters say it isn't English, and a short take keeps the engine's answer either way.
        let english = UnnamedStub(free: (.english, 1))
        #expect(settle(long + " ąžuolas", [.english, .lithuanian], engine: .lithuanian, english) == .lithuanian)
        #expect(settle(sentence, [.english, .malay], engine: .malay, english) == .malay)
    }

    @Test func aConfidentNameableCandidateBeatsTheUnnamed() {
        let german = UnnamedStub(free: (.german, 0.3))
        #expect(settle(long, [.english, .german, .lithuanian], engine: .english, german) == .german)
    }

    @Test func aShortTextNeedsTheEngineOrALetterToBeUnnamed() {
        let auto: [DictationLanguage] = [.english, .lithuanian]
        #expect(settle("Restart the Kubernetes pod", auto, engine: .english) == .english)
        #expect(settle("Restart the Kubernetes pod", auto, engine: nil) == .english)
        #expect(settle("Restart the Kubernetes pod", [.lithuanian, .english], engine: nil) == .lithuanian)
        #expect(settle("eisiu į turgų rytoj", auto, engine: nil) == .lithuanian)
        #expect(settle("eisiu į turgų rytoj", auto, engine: .english) == .english)
        #expect(settle("eisiu į turgų rytoj", auto, engine: .lithuanian) == .lithuanian)
    }

    @Test func eightWordsAreEnoughToBeUnnamed() {
        let seven = "one two three four five six seven"
        #expect(settle(seven, [.english, .lithuanian], engine: .english) == .english)
        #expect(settle(seven + " eight", [.english, .lithuanian], engine: .english) == .lithuanian)
    }

    @Test func aLetterPicksBetweenUnnamedCandidates() {
        let auto: [DictationLanguage] = [.english, .lithuanian, .latvian]
        let latvian = "rīt es došos uz tirgu"
        #expect(settle(latvian, auto, engine: nil) == .latvian)
        #expect(settle(latvian + " un nopirkšu maizi", auto, engine: .english) == .latvian)
        #expect(settle("one two three four five six seven eight", auto, engine: nil) == .lithuanian)
    }

    @Test func anExplicitLanguageIgnoresTheText() {
        #expect(resolver([(.german, 0.99)]).resolve(.explicit(.polish), text: sentence, engine: .polish) == .polish)
        #expect(resolver([(.german, 0.99)]).resolve(.explicit(.polish), text: sentence, engine: nil) == .polish)
    }

    @Test func noDetectorMeansTheFirstCandidate() {
        #expect(LanguageResolver(detector: nil).detect(sentence, candidates: [.german, .english]) == .german)
    }

    @Test func aSettledRequestNeverDetects() {
        let always = resolver([(.german, 0.99)])
        #expect(always.resolve(.explicit(.polish), text: sentence) == .polish)
        #expect(always.resolve(.auto(candidates: [.spanish]), text: sentence) == .spanish)
        #expect(always.resolve(.auto(candidates: [.english, .german]), text: sentence) == .german)
    }
}
