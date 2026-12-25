import Foundation
import MouthtypeCore
import NaturalLanguage

/// Apple's `NLLanguageRecognizer`. It has no model for some languages, and held to [English, Lithuanian] it calls
/// Lithuanian text English with full confidence, so `LanguageResolver` also asks it without a list.
struct NLLanguageDetector: LanguageDetector {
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
        candidates.isEmpty ? [] : Self.recognize(text, among: candidates)
    }

    func bestGuess(for text: String) -> (language: DictationLanguage, confidence: Double)? {
        Self.recognize(text, among: []).first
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
