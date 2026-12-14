import Foundation

/// Finds a spoken tone phrase ("casual mode") at the very start of a take and cuts it off, so that one take is cleaned
/// with the tone it names.
///
/// It runs on the engine's transcript, like `SpokenSend`, so only words the user actually said can switch the tone. The
/// phrase counts only as the first words of the text, matched on whole words with a case-insensitive comparison, with
/// only whitespace before it and a pause after it, shown as a comma, period, colon, exclamation or question mark or the
/// end of the text ("Casual mode, see you at six." matches; "Casual Friday is fun", "I'm in formal mode now" and
/// "Casual mode is my favorite setting" don't). Any Unicode whitespace may separate its words. A take
/// left with nothing but whitespace and punctuation after the cut strips to an empty string.
public struct SpokenTone: Sendable, Equatable {
    /// What a match hands back.
    public struct Match: Sendable, Equatable {
        /// The text without its opening phrase. Empty when nothing else was said.
        public var text: String
        /// The tone the phrase names.
        public var preset: StylePreset
        /// The words of the phrase as matched, in order, for trimming word timings.
        public var phrase: [String]
    }

    private struct Phrase: Sendable, Equatable {
        var words: [String]
        var preset: StylePreset
    }

    /// The phrases, longest first.
    private var phrases: [Phrase] = [
        Phrase(words: ["very", "casual", "mode"], preset: .veryCasual),
        Phrase(words: ["formal", "mode"], preset: .formal),
        Phrase(words: ["casual", "mode"], preset: .casual),
    ]

    public init() {}

    /// The text without its opening phrase and the tone it names, or nil when the text doesn't start with one.
    public func match(_ text: String) -> Match? {
        let chars = Array(text)
        guard !phrases.isEmpty, !chars.isEmpty else { return nil }
        let words = TextScan.words(chars, chars)
        for phrase in phrases where phrase.words.count <= words.count {
            let span = Array(words[..<phrase.words.count])
            guard let first = span.first, let last = span.last,
                chars[..<first.start].allSatisfy(\.isWhitespace),
                zip(span, phrase.words).allSatisfy({ word, expected in
                    String(chars[word.start..<word.end]).compare(expected, options: .caseInsensitive) == .orderedSame
                }),
                zip(span, span.dropFirst()).allSatisfy({ a, b in chars[a.end..<b.start].allSatisfy(\.isWhitespace) })
            else { continue }
            // The pause after the phrase shows as a separator, or the text ends there. Without one the words are part of the
            // sentence ("Casual mode is my favorite setting").
            var rest = last.end
            while rest < chars.count, chars[rest].isWhitespace { rest += 1 }
            if rest < chars.count {
                guard Self.separators.contains(chars[rest]) else { continue }
                rest += 1
            }
            let remainder = String(chars[rest...]).drop(while: \.isWhitespace)
            let kept = SpokenSend.hasContent(String(remainder)) ? String(remainder) : ""
            return Match(text: kept, preset: phrase.preset, phrase: phrase.words)
        }
        return nil
    }

    /// The word timings left once the opening phrase is cut. The leading timings are matched against the phrase's words in
    /// order, ignoring case and the punctuation around a word; a punctuation-only timing among them goes too. The first
    /// timing that doesn't match stops the walk and stays.
    public static func trimmed(_ words: [WordTiming], phrase: [String]) -> [WordTiming] {
        var remaining = phrase[...]
        var drop = 0
        while drop < words.count {
            let bare = words[drop].word.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            if bare.isEmpty {
                drop += 1
            } else if let expected = remaining.first, bare.compare(expected, options: .caseInsensitive) == .orderedSame {
                drop += 1
                remaining.removeFirst()
            } else {
                break
            }
        }
        return Array(words[drop...])
    }

    /// The same phrases without any whose words overlap one of `heard` (the heard and written text of each saved spelling
    /// and rule): one holds the other as a run of whole words, compared case-insensitively. A rewrite rule on a phrase's
    /// words could change what the take says, so those phrases never switch the tone.
    public func excluding(heard: [String]) -> SpokenTone {
        let heardWords = heard.map { $0.split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init) }
        func same(_ a: String, _ b: String) -> Bool { a.compare(b, options: .caseInsensitive) == .orderedSame }
        func contains(_ big: [String], _ small: [String]) -> Bool {
            guard !small.isEmpty, small.count <= big.count else { return false }
            return (0...(big.count - small.count)).contains { start in
                zip(big[start...], small).allSatisfy(same)
            }
        }
        var kept = self
        kept.phrases = phrases.filter { phrase in
            !heardWords.contains { contains($0, phrase.words) || contains(phrase.words, $0) }
        }
        return kept
    }

    private static let separators: Set<Character> = [",", ".", ":", "!", "?"]
}
