import Foundation
import MouthtypeCore
import NaturalLanguage

/// `NLLanguageRecognizer` constrained to the candidate set, which it handles far better than all 38 languages.
///
/// It has no model for some of them, and held to [English, Lithuanian] it calls Lithuanian text English with full
/// confidence. With such a candidate the recognizer is also asked without the constraint: a confident answer that is a
/// candidate stands, and anything else is the first candidate it can't name.
struct NLLanguageDetector: LanguageDetector {
    /// The least confidence an unconstrained answer needs when a candidate can't be named. Measured on FLEURS test
    /// transcripts of English and the six such languages, at 3, 5 and 8 words and whole: higher starts losing short
    /// English to the other language, and lower wins nothing back.
    static let unconstrainedConfidence = 0.2

    /// The languages the recognizer can answer with, asked once: held to one it has no model for, it answers nothing.
    /// `NLLanguage`'s constants aren't that list, because they include Malay. Each is asked by one identifier alone, since
    /// held to both Chinese scripts it can answer nothing for text that's in neither.
    static let nameable = Set(
        DictationLanguage.allCases.filter { language in
            let recognizer = NLLanguageRecognizer()
            recognizer.languageConstraints = [NLLanguage(rawValue: language.appleCode)]
            recognizer.processString("Hello there")
            return recognizer.dominantLanguage != nil
        })

    func canName(_ language: DictationLanguage) -> Bool { Self.nameable.contains(language) }

    func hypotheses(for text: String, among candidates: [DictationLanguage]) -> [(language: DictationLanguage, confidence: Double)] {
        guard !candidates.isEmpty else { return [] }
        guard let unnamed = candidates.first(where: { !Self.nameable.contains($0) }) else {
            return Self.recognize(text, among: candidates)
        }
        // These are decisions rather than probabilities, so they clear any caller's threshold.
        if let best = Self.recognize(text, among: []).first, candidates.contains(best.language),
            best.confidence >= Self.unconstrainedConfidence
        {
            return [(best.language, 1)]
        }
        return [(unnamed, 1)]
    }

    /// Held to `candidates`, every one it answers with, most likely first. With none, only its top answer, and nothing
    /// when that isn't a supported language.
    private static func recognize(_ text: String, among candidates: [DictationLanguage])
        -> [(language: DictationLanguage, confidence: Double)]
    {
        let recognizer = NLLanguageRecognizer()
        let codes = candidates.flatMap(\.appleCodes)
        if !codes.isEmpty { recognizer.languageConstraints = codes.map { NLLanguage(rawValue: $0) } }
        recognizer.processString(text)
        var found: [DictationLanguage: Double] = [:]
        for (name, confidence) in recognizer.languageHypotheses(withMaximum: max(codes.count, 1)) {
            // Chinese comes back once per script.
            if let language = DictationLanguage(code: name.rawValue) { found[language, default: 0] += confidence }
        }
        return found.map { (language: $0.key, confidence: $0.value) }.sorted { $0.confidence > $1.confidence }
    }
}
