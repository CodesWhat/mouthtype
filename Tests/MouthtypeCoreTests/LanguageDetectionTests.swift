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

    @Test func confidentTextBeatsTheEnginesAnswer() {
        let auto = DictationLanguageRequest.auto(candidates: [.english, .german])
        #expect(resolver([(.german, 0.9)]).resolve(auto, text: sentence, engine: .english) == .german)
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
