import Foundation

/// Finds a spoken send phrase ("send it") at the very end of a take and cuts it off.
///
/// The phrase counts only as the last words of the text, matched case-insensitively on whole words, with any trailing
/// punctuation ignored ("Sounds good, send it." matches; "send it to Dana" and "resend it" don't). The text before it
/// loses whatever the cut leaves dangling: a trailing comma, colon, semicolon or dash goes, and the sentence ending the
/// phrase carried ("." "!" "?") moves onto the remaining words when they have none of their own. A take that is only the
/// phrase strips to an empty string.
public struct SpokenSend: Sendable, Equatable {
    /// The phrases, lowercased, split into words, longest first.
    private let phrases: [[String]]

    public init(phrases: [String]) {
        var seen = Set<[String]>()
        self.phrases =
            phrases
            .map { phrase in
                let chars = Array(phrase)
                return TextScan.words(chars, TextScan.lowered(chars)).map(\.lower)
            }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .sorted { $0.count > $1.count }
    }

    /// The text without its closing phrase, or nil when it doesn't end with one. Empty when nothing else was said.
    public func strip(_ text: String) -> String? {
        let chars = Array(text)
        guard !phrases.isEmpty, !chars.isEmpty else { return nil }
        let words = TextScan.words(chars, TextScan.lowered(chars))
        guard let last = words.last else { return nil }
        // Only punctuation and spaces may follow the phrase.
        let tail = chars[last.end...]
        guard tail.allSatisfy({ !TextScan.isWordChar($0) }) else { return nil }

        for phrase in phrases where phrase.count <= words.count {
            let span = words[(words.count - phrase.count)...]
            guard span.map(\.lower) == phrase else { continue }
            let gapsAreSpaces = zip(span, span.dropFirst()).allSatisfy { TextScan.onlySpaces(chars, $0.end, $1.start) }
            guard gapsAreSpaces, let first = span.first else { continue }
            return Self.remainder(Array(chars[..<first.start]), tail: tail)
        }
        return nil
    }

    private static let dangling: Set<Character> = [",", ";", ":", "-", "\u{2013}", "\u{2014}"]
    private static let sentenceEnds: Set<Character> = [".", "!", "?"]

    private static func remainder(_ head: [Character], tail: ArraySlice<Character>) -> String {
        var end = head.count
        var droppedDangling = false
        while end > 0 {
            let c = head[end - 1]
            if c.isWhitespace { end -= 1 } else if dangling.contains(c) { end -= 1; droppedDangling = true } else { break }
        }
        guard head[..<end].contains(where: TextScan.isWordChar) else { return "" }
        var result = String(head[..<end])
        if let ending = tail.last(where: { sentenceEnds.contains($0) }),
            droppedDangling || head[end - 1].isLetter || head[end - 1].isNumber
        {
            result.append(ending)
        }
        return result
    }
}
