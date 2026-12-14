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
    /// Rules' heard texts (see `excluding`). A phrase whose cut overlaps an occurrence of one of these that the
    /// dictionary would match in the transcript never asks for a send.
    private var heardRules: [String] = []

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
            guard gapsAreSpace, let first = span.first else { continue }
            let head = Array(chars[..<first.start])
            guard !overlapsHeardRule(chars, cut: Self.cutStart(head)..<chars.count) else { continue }
            return (Self.remainder(head, tail: tail), phrase.count, first.start)
        }
        return nil
    }

    /// Whether the dictionary would match a rule's heard text at a span that overlaps `cut` (Character offsets), the text
    /// the send drops: the phrase, what follows it, and the dangling comma or dash and spaces before it. The cut text
    /// never reaches the dictionary, so a rule across it couldn't run. This asks the dictionary's own matcher, so it
    /// matches whatever the dictionary would, punctuation included. "please send" overlaps the "send it" of "Okay,
    /// please send it".
    private func overlapsHeardRule(_ chars: [Character], cut: Range<Int>) -> Bool {
        guard !heardRules.isEmpty else { return false }
        let matcher = PhraseMatcher.shared(patterns: heardRules)
        let lower = TextScan.lowered(chars)
        // `matches` is what the dictionary replaces, leftmost-longest and non-overlapping. `allMatches` adds the hits it
        // skips, though a pattern never overlaps its own previous hit there, so neither list alone covers every case.
        let hits = matcher.matches(chars, lower: lower) + matcher.allMatches(chars, lower: lower)
        return hits.contains { $0.range.lowerBound < cut.upperBound && $0.range.upperBound > cut.lowerBound }
    }

    private static func sameWord(_ a: String, _ b: String) -> Bool { a.compare(b, options: .caseInsensitive) == .orderedSame }

    /// The word timings left once the text from Character offset `cut` on is stripped. The stripped words are matched
    /// against the timings from the end, one to one, ignoring case and the punctuation around a word, and a timing is
    /// dropped only on an exact match (a punctuation-only timing among them goes too). The first timing that doesn't
    /// match stops the walk and stays, so ASR gluing "good-send" into one word keeps its timing.
    public static func trimmed(_ words: [WordTiming], in text: String, cut: Int) -> [WordTiming] {
        let chars = Array(text)
        guard cut >= 0, cut < chars.count else { return words }
        var remaining = TextScan.words(chars, chars)
            .filter { $0.start >= cut }
            .map { String(chars[$0.start..<$0.end]) }
        var keep = words.count
        while keep > 0, let expected = remaining.last {
            let word = words[keep - 1].word.trimmingCharacters(in: .whitespacesAndNewlines)
            let bare = word.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            if bare.isEmpty {
                keep -= 1
            } else if sameWord(bare, expected) {
                keep -= 1
                remaining.removeLast()
            } else {
                break
            }
        }
        return Array(words[..<keep])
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
            var rest = Substring(line.drop(while: \.isWhitespace))
            // One list marker ("1. ", "2) ") may open a line; whatever follows it is content, even another number.
            let digits = rest.prefix(while: { $0.isASCII && $0.isNumber })
            if !digits.isEmpty {
                let after = rest.dropFirst(digits.count)
                if let mark = after.first, mark == "." || mark == ")", after.dropFirst().first?.isWhitespace ?? true {
                    rest = after.dropFirst()
                }
            }
            if rest.contains(where: { !$0.isWhitespace && !isPlainPunctuation($0) }) { return true }
        }
        return false
    }

    /// The same phrases without any whose words overlap one of `heard` (the heard and written text of each saved spelling
    /// and rule, since vocabulary boosting can supply a phrase from either): one
    /// holds the other as a run of whole words, compared case-insensitively. A rewrite rule on a phrase's words could
    /// change what the take says, so those phrases never ask for a send.
    public func excluding(heard: [String]) -> SpokenSend {
        let heardWords = heard.map { $0.split(whereSeparator: { !TextScan.isWordChar($0) }).map(String.init) }
        func same(_ a: String, _ b: String) -> Bool { a.compare(b, options: .caseInsensitive) == .orderedSame }
        func contains(_ big: [String], _ small: [String]) -> Bool {
            guard !small.isEmpty, small.count <= big.count else { return false }
            return (0...(big.count - small.count)).contains { start in
                zip(big[start...], small).allSatisfy(same)
            }
        }
        var kept = self
        kept.heardRules = heardRules + heard.filter { !$0.isEmpty }
        kept.phrases = phrases.filter { phrase in
            !heardWords.contains { contains($0, phrase) || contains(phrase, $0) }
        }
        return kept
    }

    private static let dangling: Set<Character> = [",", ";", ":", "-", "\u{2013}", "\u{2014}"]
    private static let sentenceEnds: Set<Character> = [".", "!", "?"]

    /// Where the cut starts in `head`, the text before the phrase: the whitespace and dangling punctuation closing it go
    /// with the phrase, and all of it when nothing was dictated.
    private static func cutStart(_ head: [Character]) -> Int {
        guard hasContent(String(head)) else { return 0 }
        var end = head.count
        while end > 0, head[end - 1].isWhitespace || dangling.contains(head[end - 1]) { end -= 1 }
        return end
    }

    private static func remainder(_ head: [Character], tail: ArraySlice<Character>) -> String {
        // Nothing but whitespace and punctuation before the phrase means nothing was dictated.
        guard hasContent(String(head)) else { return "" }
        let end = cutStart(head)
        let droppedDangling = head[end...].contains { dangling.contains($0) }
        var result = String(head[..<end])
        // A dash that follows an ending ("Ready! - send it.") leaves the ending in place; the period only goes where there is none.
        let lastKept = end > 0 ? head[end - 1] : nil
        if let ending = tail.last(where: { sentenceEnds.contains($0) }),
            let lastKept, !sentenceEnds.contains(lastKept) && (droppedDangling || lastKept.isLetter || lastKept.isNumber)
        {
            result.append(ending)
        }
        return result
    }
}
