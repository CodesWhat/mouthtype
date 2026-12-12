import Foundation

/// Finds a spoken send phrase ("send it") at the very end of a take and cuts it off.
///
/// It runs on the engine's transcript, before snippets, spoken commands and cleanup, so only words the user actually said
/// can ask for a send. The phrase counts only as the last words of the text, matched on whole words with a
/// case-insensitive comparison, with only punctuation and spaces after it ("Sounds good, send it." matches; "send it to
/// Dana", "resend it" and "send it 👍" don't). Any Unicode whitespace may separate its words. The text before it loses
/// whatever the cut leaves dangling: a trailing comma, colon, semicolon or dash goes, and the sentence ending the phrase
/// carried ("." "!" "?") moves onto the remaining words when they have none of their own. A take left with nothing but
/// whitespace and punctuation strips to an empty string; a symbol or emoji counts as content.
///
/// A phrase is made of letters and numbers separated by whitespace. One with any other character ("C++") is dropped,
/// never shortened, so a list with no usable phrase matches nothing.
public struct SpokenSend: Sendable, Equatable {
    /// The usable phrases as lists of words, longest first.
    private var phrases: [[String]]
    /// Rules' heard texts as lists of words (see `excluding`). A phrase that shares words with an occurrence of one of
    /// these in the transcript never asks for a send.
    private var heardRules: [[String]] = []

    public init(phrases: [String]) {
        var seen = Set<[String]>()
        self.phrases =
            phrases
            .map { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
            .filter { words in
                !words.isEmpty && words.allSatisfy { $0.allSatisfy { $0.isLetter || $0.isNumber } }
            }
            .filter { seen.insert($0.map { $0.lowercased() }).inserted }
            .sorted { $0.count > $1.count }
    }

    /// The text without its closing phrase, or nil when it doesn't end with one. Empty when nothing else was said.
    public func strip(_ text: String) -> String? { match(text)?.text }

    /// `strip`, with how many words the phrase took and the Character offset in `text` where the phrase begins.
    public func match(_ text: String) -> (text: String, phraseWords: Int, cut: Int)? {
        let chars = Array(text)
        guard !phrases.isEmpty, !chars.isEmpty else { return nil }
        let words = TextScan.words(chars, chars)
        guard let last = words.last else { return nil }
        // Only punctuation and spaces may follow the phrase.
        let tail = chars[last.end...]
        guard tail.allSatisfy({ $0.isWhitespace || Self.isPlainPunctuation($0) }) else { return nil }

        for phrase in phrases where phrase.count <= words.count {
            let span = Array(words[(words.count - phrase.count)...])
            let sameWords = zip(span, phrase).allSatisfy { word, expected in
                String(chars[word.start..<word.end]).compare(expected, options: .caseInsensitive) == .orderedSame
            }
            guard sameWords else { continue }
            let gapsAreSpace = zip(span, span.dropFirst()).allSatisfy { a, b in
                chars[a.end..<b.start].allSatisfy(\.isWhitespace)
            }
            guard gapsAreSpace, let first = span.first, let last = span.last else { continue }
            guard !overlapsHeardRule(chars, phrase: first.start..<last.end) else { continue }
            return (Self.remainder(Array(chars[..<first.start]), tail: tail), phrase.count, first.start)
        }
        return nil
    }

    /// Whether a rule's heard words occur in `chars` as a run of whole words, case-insensitively, at a span that overlaps
    /// `phrase` (Character offsets). "please send" overlaps the "send it" of "Okay, please send it".
    private func overlapsHeardRule(_ chars: [Character], phrase: Range<Int>) -> Bool {
        guard !heardRules.isEmpty else { return false }
        let tokens = Self.alphanumericWords(chars)
        for rule in heardRules where rule.count <= tokens.count {
            for start in 0...(tokens.count - rule.count) {
                let run = tokens[start..<(start + rule.count)]
                guard zip(run, rule).allSatisfy({ Self.sameWord(String(chars[$0]), $1) }) else { continue }
                if run.first!.lowerBound < phrase.upperBound && run.last!.upperBound > phrase.lowerBound { return true }
            }
        }
        return false
    }

    /// Runs of letters and numbers, as Character ranges.
    private static func alphanumericWords(_ chars: [Character]) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var i = 0
        while i < chars.count {
            guard chars[i].isLetter || chars[i].isNumber else { i += 1; continue }
            var j = i + 1
            while j < chars.count, chars[j].isLetter || chars[j].isNumber { j += 1 }
            result.append(i..<j)
            i = j
        }
        return result
    }

    private static func sameWord(_ a: String, _ b: String) -> Bool { a.compare(b, options: .caseInsensitive) == .orderedSame }

    /// The word timings left once the text from Character offset `cut` on is stripped. Each timing is located in `text`
    /// by its word, in order; one that lies entirely inside the stripped part goes, and one that starts before the cut
    /// (ASR glued "good-send" into one word) stays as the engine gave it. A timing whose word can't be found stays.
    public static func trimmed(_ words: [WordTiming], in text: String, cut: Int) -> [WordTiming] {
        let chars = Array(text)
        var cursor = 0
        return words.filter { timing in
            let word = Array(timing.word.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !word.isEmpty, let start = locate(word, in: chars, from: cursor) else { return true }
            cursor = start + word.count
            return start < cut
        }
    }

    private static func locate(_ word: [Character], in chars: [Character], from cursor: Int) -> Int? {
        var begin = cursor
        while begin < chars.count, chars[begin].isWhitespace { begin += 1 }
        func matches(at i: Int) -> Bool { i + word.count <= chars.count && chars[i..<(i + word.count)].elementsEqual(word) }
        if matches(at: begin) { return begin }
        return (begin..<max(begin, chars.count)).first(where: matches(at:))
    }

    /// A Character is punctuation only when it is one scalar. A keycap or flag sequence starts with a punctuation or
    /// symbol scalar but is an emoji, so it is content.
    static func isPlainPunctuation(_ c: Character) -> Bool {
        c.unicodeScalars.count == 1 && c.isPunctuation
    }

    /// Whether `text` holds anything beyond whitespace, punctuation and list markers ("- ", "1. "). The one test for
    /// "nothing was said", used on the words before the phrase and on the cleaned text.
    public static func hasContent(_ text: String) -> Bool {
        for line in text.split(whereSeparator: \.isNewline) {
            var rest = Substring(line)
            // Any run of list markers ("1. ", "2) ", "- ", "* ", "• ") separated by whitespace is nothing said.
            while true {
                rest = Substring(rest.drop(while: \.isWhitespace))
                if let bullet = rest.first, "-*\u{2022}".contains(bullet), rest.dropFirst().first?.isWhitespace ?? true {
                    rest = rest.dropFirst()
                    continue
                }
                let digits = rest.prefix(while: { $0.isASCII && $0.isNumber })
                guard !digits.isEmpty else { break }
                let after = rest.dropFirst(digits.count)
                guard let mark = after.first, mark == "." || mark == ")", after.dropFirst().first?.isWhitespace ?? true else { break }
                rest = after.dropFirst()
            }
            if rest.contains(where: { !$0.isWhitespace && !isPlainPunctuation($0) }) { return true }
        }
        return false
    }

    /// The same phrases without any whose words overlap one of `heard` (a saved spelling's or rule's heard text): one
    /// holds the other as a run of whole words, compared case-insensitively. A rewrite rule on a phrase's words could
    /// change what the take says, so those phrases never ask for a send.
    public func excluding(heard: [String]) -> SpokenSend {
        let heardWords = heard.map { $0.split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init) }
        func same(_ a: String, _ b: String) -> Bool { a.compare(b, options: .caseInsensitive) == .orderedSame }
        func contains(_ big: [String], _ small: [String]) -> Bool {
            guard !small.isEmpty, small.count <= big.count else { return false }
            return (0...(big.count - small.count)).contains { start in
                zip(big[start...], small).allSatisfy(same)
            }
        }
        var kept = self
        kept.heardRules = heardRules + heardWords.filter { !$0.isEmpty }
        kept.phrases = phrases.filter { phrase in
            !heardWords.contains { contains($0, phrase) || contains(phrase, $0) }
        }
        return kept
    }

    private static let dangling: Set<Character> = [",", ";", ":", "-", "\u{2013}", "\u{2014}"]
    private static let sentenceEnds: Set<Character> = [".", "!", "?"]

    private static func remainder(_ head: [Character], tail: ArraySlice<Character>) -> String {
        // Nothing but whitespace and punctuation before the phrase means nothing was dictated.
        guard hasContent(String(head)) else { return "" }
        var end = head.count
        var droppedDangling = false
        while end > 0 {
            let c = head[end - 1]
            if c.isWhitespace { end -= 1 } else if dangling.contains(c) { end -= 1; droppedDangling = true } else { break }
        }
        var result = String(head[..<end])
        if let ending = tail.last(where: { sentenceEnds.contains($0) }),
            droppedDangling || head[end - 1].isLetter || head[end - 1].isNumber
        {
            result.append(ending)
        }
        return result
    }
}
