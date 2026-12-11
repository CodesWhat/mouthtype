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
    private let phrases: [[String]]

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
    public func strip(_ text: String) -> String? {
        let chars = Array(text)
        guard !phrases.isEmpty, !chars.isEmpty else { return nil }
        let words = TextScan.words(chars, chars)
        guard let last = words.last else { return nil }
        // Only punctuation and spaces may follow the phrase.
        let tail = chars[last.end...]
        guard tail.allSatisfy({ $0.isWhitespace || $0.isPunctuation }) else { return nil }

        for phrase in phrases where phrase.count <= words.count {
            let span = Array(words[(words.count - phrase.count)...])
            let sameWords = zip(span, phrase).allSatisfy { word, expected in
                String(chars[word.start..<word.end]).compare(expected, options: .caseInsensitive) == .orderedSame
            }
            guard sameWords else { continue }
            let gapsAreSpace = zip(span, span.dropFirst()).allSatisfy { a, b in
                chars[a.end..<b.start].allSatisfy(\.isWhitespace)
            }
            guard gapsAreSpace, let first = span.first else { continue }
            return Self.remainder(Array(chars[..<first.start]), tail: tail)
        }
        return nil
    }

    private static let dangling: Set<Character> = [",", ";", ":", "-", "\u{2013}", "\u{2014}"]
    private static let sentenceEnds: Set<Character> = [".", "!", "?"]

    private static func remainder(_ head: [Character], tail: ArraySlice<Character>) -> String {
        // Nothing but whitespace and punctuation before the phrase means nothing was dictated.
        guard head.contains(where: { !$0.isWhitespace && !$0.isPunctuation }) else { return "" }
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
