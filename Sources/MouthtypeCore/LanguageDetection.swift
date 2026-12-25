import Foundation

/// Ranks how likely a transcript is to be in each of a set of candidate languages. The recognizer behind it lives in the
/// platform target, so Core stays testable and Linux-neutral.
public protocol LanguageDetector: Sendable {
    /// Hypotheses restricted to `candidates`, most likely first, each with a confidence from 0 to 1.
    func hypotheses(for text: String, among candidates: [DictationLanguage]) -> [(language: DictationLanguage, confidence: Double)]

    /// The most likely language of all the recognizer knows, or nil when that isn't a supported one.
    func bestGuess(for text: String) -> (language: DictationLanguage, confidence: Double)?

    /// Whether the recognizer has a model for `language`. Held to a list, it can never answer with one it has none for.
    func canName(_ language: DictationLanguage) -> Bool
}

extension LanguageDetector {
    public func bestGuess(for text: String) -> (language: DictationLanguage, confidence: Double)? { nil }
    public func canName(_ language: DictationLanguage) -> Bool { true }
}

/// Settles an Auto take's language from its transcript and the speech model's answer. `settle` holds the whole rule.
public struct LanguageResolver: Sendable {
    public static let defaultConfidence = 0.5
    public static let defaultMinimumWords = 3
    /// More than one word in this many has to be in a non-Latin script before the script names the language. At or under
    /// that, they're read as names in a sentence of another language: "Ask 佐藤さん about the deploy" is two in six.
    public static let scriptShare = 3
    /// The least confidence an unconstrained answer needs when a candidate can't be named. Measured on FLEURS test
    /// transcripts: higher starts losing short English to the other language, and lower wins nothing back.
    public static let unconstrainedConfidence = 0.2
    /// Under this many words the speech model's answer beats the reading of Latin text, and nothing is taken to be in a
    /// language by elimination: short English is read wrong too often. From this many on, the text comes first.
    public static let shortTakeWords = 8
    /// How sure the recognizer has to be that a longer text is English to overrule an answer it can't name. It reads some
    /// Estonian, Lithuanian and Maltese sentences as English, some at 0.9.
    public static let englishOverUnnamedConfidence = 0.95

    public var detector: (any LanguageDetector)?
    public var confidence: Double
    public var minimumWords: Int

    public init(
        detector: (any LanguageDetector)?, confidence: Double = LanguageResolver.defaultConfidence,
        minimumWords: Int = LanguageResolver.defaultMinimumWords
    ) {
        self.detector = detector
        self.confidence = confidence
        self.minimumWords = minimumWords
    }

    public func detect(_ text: String, candidates: [DictationLanguage]) -> DictationLanguage {
        settle(text, candidates: candidates, engine: nil)
    }

    /// The take's language: the request's own answer when it settles one, otherwise the detection.
    public func resolve(_ request: DictationLanguageRequest, text: String) -> DictationLanguage {
        request.resolved ?? detect(text, candidates: request.possibleLanguages)
    }

    /// The language of a finished take, where `engine` is what the speech model reported, if anything.
    public func resolve(_ request: DictationLanguageRequest, text: String, engine: DictationLanguage?) -> DictationLanguage {
        if let settled = request.resolved { return engine ?? settled }
        return settle(text, candidates: request.possibleLanguages, engine: engine)
    }

    /// Read top to bottom: the first step that can answer does, and one that can't ends on the engine's answer, then the
    /// primary language. Whisper reports the language of the last audio it heard, which a short tail can get wrong, so the
    /// text usually comes before the engine's answer.
    private func settle(_ text: String, candidates all: [DictationLanguage], engine answer: DictationLanguage?) -> DictationLanguage {
        var candidates = all
        let engine = answer.flatMap { all.contains($0) ? $0 : nil }
        guard candidates.count > 1, let detector else { return engine ?? candidates.first ?? .english }
        let words = Self.words(in: text)

        // a. Script. Letters outside Latin narrow the choice to the candidates that write with them.
        let writers = candidates.filter { candidate in words.contains { Self.isWritten($0.text, in: candidate) } }
        if !writers.isEmpty {
            if let engine, writers.contains(engine) { return engine }
            let share = Self.share(of: writers, in: words, of: text)
            if share.inScript * Self.scriptShare > share.all {
                if writers.contains(.japanese), text.unicodeScalars.contains(where: Script.kana.contains) { return .japanese }
                if writers.count == 1 { return writers[0] }
                if let lettered = Self.byOwnLetters(text, among: writers) { return lettered }
                guard words.count >= minimumWords, let best = detector.hypotheses(for: text, among: writers).first,
                    best.confidence >= confidence
                else { return writers[0] }
                return best.language
            }
            // Too few words for that: a name in another language's sentence, so its writers are out of the running.
            let others = candidates.filter { !writers.contains($0) }
            if !others.isEmpty { candidates = others }
        } else if text.contains(where: \.isLetter) {
            // Latin text isn't Japanese or Russian, whichever is listed first.
            let latin = candidates.filter { Self.scripts(of: $0).isEmpty }
            if latin.count < candidates.count, !latin.isEmpty {
                // With one left, a longer text is in it, whatever the engine heard at the end.
                if latin.count == 1, words.count >= Self.shortTakeWords { return latin[0] }
                // With the first language ruled out, English is the fallback when it's listed.
                let english = Self.scripts(of: candidates[0]).isEmpty ? [] : latin.filter { $0 == .english }
                candidates = english + latin.filter { !english.contains($0) }
            }
        }
        let primary = candidates.first ?? .english
        // A short take is one stretch of audio, so the engine heard all of it.
        if let engine, words.count < Self.shortTakeWords { return engine }
        guard candidates.count > 1, words.count >= minimumWords else { return engine ?? primary }

        // b. The engine named a language the recognizer can't. Only a plain reading of the text as English, with none of that
        // language's letters, beats it.
        if let engine, !detector.canName(engine) {
            if candidates.contains(.english), Self.byOwnLetters(text, among: [engine]) == nil,
                let free = detector.bestGuess(for: text), free.language == .english,
                free.confidence >= Self.englishOverUnnamedConfidence
            {
                return .english
            }
            return engine
        }

        // c. A confident reading of the text as a candidate the recognizer can name.
        let nameable = candidates.filter(detector.canName)
        let unnamed = candidates.filter { !detector.canName($0) }
        func held() -> DictationLanguage? {
            guard !nameable.isEmpty, let best = detector.hypotheses(for: text, among: nameable).first,
                nameable.contains(best.language), best.confidence >= confidence
            else { return nil }
            return best.language
        }
        if unnamed.isEmpty { return held() ?? engine ?? primary }
        if let free = detector.bestGuess(for: text), nameable.contains(free.language), free.confidence >= Self.unconstrainedConfidence {
            return free.language
        }

        // d. By elimination, one the recognizer can't name. A letter of its own alphabet says which.
        // Numbers and names are no sign of a language, so it takes words, and enough of them in lower case.
        let lettered = Self.byOwnLetters(text, among: unnamed, sharedWith: nameable)
        let spelled = words.filter { Self.isSpelled($0.text) }
        let lowercase = spelled.filter { $0.text.first?.isLowercase == true }.count
        if spelled.count >= Self.shortTakeWords, lowercase * 2 > spelled.count { return lettered ?? unnamed[0] }
        // A shorter text isn't enough to overrule the engine, and with no engine answer it takes a letter.
        if let engine { return engine }
        if let lettered { return lettered }
        // With no letter to go on, the recognizer still says which of two or more it can name. With only one it would
        // answer that for anything, so a short text stays with the first language.
        if nameable.count > 1 || words.count >= Self.shortTakeWords { return held() ?? primary }
        return primary
    }

    private typealias Word = (text: String, range: Range<String.Index>)

    private static func words(in text: String) -> [Word] {
        var words: [Word] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .byWords) { word, range, _, _ in
            if let word, word.contains(where: { $0.isLetter || $0.isNumber }) { words.append((word, range)) }
        }
        return words
    }

    /// A word of letters alone, as opposed to a number or a unit like "2.4Ghz".
    private static func isSpelled(_ word: String) -> Bool {
        // Not `isNumber`, which 一 is: 一下 is a word.
        word.contains(where: \.isLetter) && !word.unicodeScalars.contains { $0.properties.generalCategory == .decimalNumber }
    }

    /// How many words are in the script of `writers`, out of how many. Numbers belong to every language, so they're left
    /// out: "11:35 बजे" is all Hindi. Two neighboring pieces in the script count once, because that's how a name comes
    /// apart: 佐藤|さん, 王|小明, Иван Петров.
    private static func share(of writers: [DictationLanguage], in words: [Word], of text: String) -> (inScript: Int, all: Int) {
        let counted = words.filter { isSpelled($0.text) }
        let inScript = counted.map { word in writers.contains { isWritten(word.text, in: $0) } }
        func joined(_ index: Int) -> Bool {
            guard index > 0, index < counted.count, inScript[index - 1], inScript[index] else { return false }
            let between = text[counted[index - 1].range.upperBound..<counted[index].range.lowerBound]
            if between.isEmpty { return true }
            return between.allSatisfy(\.isWhitespace)
                && [counted[index - 1], counted[index]].allSatisfy { $0.text.first?.isUppercase == true }
        }
        let pairs = counted.indices.filter { joined($0) && !joined($0 - 1) && !joined($0 + 1) }.count
        return (inScript.filter { $0 }.count - pairs, counted.count - pairs)
    }

    private enum Script {
        case kana, han, hangul, arabic, hebrew, devanagari, tamil, cyrillic, greek

        func contains(_ scalar: Unicode.Scalar) -> Bool {
            guard scalar.properties.isAlphabetic else { return false }
            let ranges: [ClosedRange<UInt32>] =
                switch self {
                case .kana: [0x3040...0x30FF, 0xFF66...0xFF9F]
                case .han: [0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F]
                case .hangul: [0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF]
                case .arabic: [0x0600...0x06FF, 0x0750...0x077F, 0x08A0...0x08FF, 0xFB50...0xFDFF, 0xFE70...0xFEFF]
                case .hebrew: [0x0590...0x05FF, 0xFB1D...0xFB4F]
                case .devanagari: [0x0900...0x097F]
                case .tamil: [0x0B80...0x0BFF]
                case .cyrillic: [0x0400...0x052F]
                case .greek: [0x0370...0x03FF, 0x1F00...0x1FFF]
                }
            return ranges.contains { $0.contains(scalar.value) }
        }
    }

    /// The non-Latin scripts a language is written in. Empty for those written in Latin.
    private static func scripts(of language: DictationLanguage) -> [Script] {
        switch language {
        case .japanese: [.kana, .han]
        case .chinese: [.han]
        case .korean: [.hangul]
        case .arabic: [.arabic]
        case .hebrew: [.hebrew]
        case .hindi: [.devanagari]
        case .tamil: [.tamil]
        case .russian, .ukrainian, .bulgarian: [.cyrillic]
        case .greek: [.greek]
        default: []
        }
    }

    private static func isWritten(_ word: String, in language: DictationLanguage) -> Bool {
        scripts(of: language).contains { script in
            // One Greek letter is a symbol (μ, Ω, π, Δ), unless it's one of the articles ο and η.
            if script == .greek, word.unicodeScalars.filter(script.contains).count < 2 {
                return ["ο", "η", "ό", "ή"].contains(word.lowercased())
            }
            return word.unicodeScalars.contains(where: script.contains)
        }
    }

    /// Letters outside a to z in the alphabets of the languages the recognizer can't name (Malay has none), and the ones
    /// that tell Ukrainian from Russian and Bulgarian.
    private static let ownLetters: [DictationLanguage: Set<Character>] = [
        .ukrainian: Set("іїєґ"), .russian: Set("ыэё"),
        .lithuanian: Set("ąčęėįšųūž"), .latvian: Set("āčēģīķļņšūž"), .estonian: Set("äöõüšž"), .slovenian: Set("čšž"),
        .maltese: Set("ċġħżàèìòù"),
    ]

    /// Those of the letters above that a language the recognizer can name writes too.
    private static let namedLetters: [DictationLanguage: Set<Character>] = [
        .croatian: Set("čšž"), .czech: Set("áčéěíšúž"), .slovak: Set("áäčéíšúž"), .finnish: Set("äö"), .german: Set("äöü"),
        .swedish: Set("äö"), .hungarian: Set("áéíóöúü"), .turkish: Set("çöü"), .polish: Set("ąę"), .french: Set("àèù"),
        .italian: Set("àèìòù"), .portuguese: Set("õ"), .catalan: Set("àèò"),
    ]

    /// The language of `languages` with the most of its own letters in `text`, the earlier one on a tie. Nil when none has any.
    /// A letter one of `others` writes too says nothing.
    private static func byOwnLetters(
        _ text: String, among languages: [DictationLanguage], sharedWith others: [DictationLanguage] = []
    ) -> DictationLanguage? {
        let shared = others.reduce(into: Set<Character>()) { $0.formUnion(namedLetters[$1] ?? []) }
        // A capitalized word after the first is likely a name, and "Jürgen" says nothing about the sentence around it.
        let read = words(in: text.precomposedStringWithCanonicalMapping).enumerated()
            .filter { $0.offset == 0 || $0.element.text.first?.isUppercase != true }
        let lowered = read.map(\.element.text).joined(separator: " ").lowercased()
        var best: (language: DictationLanguage, count: Int)?
        for language in languages {
            guard let letters = ownLetters[language] else { continue }
            let count = lowered.filter { letters.contains($0) && !shared.contains($0) }.count
            if count > best?.count ?? 0 { best = (language, count) }
        }
        return best?.language
    }
}
