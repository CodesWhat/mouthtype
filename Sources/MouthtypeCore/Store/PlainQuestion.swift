import Foundation

/// Cuts an English question down to the words worth searching for, for a search that found nothing as typed.
public enum PlainQuestion {
    /// Words no other common language spells this way. Without one the search isn't taken for English and keeps every word.
    private static let english: Set<String> = [
        "about", "did", "didn't", "does", "find", "how", "i'd", "i'm", "i've", "my", "said", "say", "show", "the", "what", "what's",
        "whats", "when", "where", "which", "who", "why",
    ]

    /// Question and filler words that say nothing about the take being looked for.
    private static let filler = english.union([
        "a", "am", "an", "and", "any", "anything", "are", "at", "be", "been", "can", "could", "do", "for", "from", "had", "has",
        "have", "he", "her", "his", "i", "in", "is", "it", "me", "mention", "mentioned", "of", "on", "or", "our", "please", "she",
        "should", "some", "something", "take", "takes", "talk", "talked", "talking", "tell", "that", "their", "there", "these",
        "they", "this", "those", "to", "told", "us", "was", "we", "were", "will", "with", "would", "you", "your", "saying",
    ])

    /// The words left once question and filler words go. Nil when a second search would be pointless or wrong: the search
    /// isn't an English question, it has nothing to drop, or nothing would be left.
    public static func keywords(in query: String) -> [String]? {
        let words = query.split(whereSeparator: \.isWhitespace)
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty }
        let keys = words.map { $0.lowercased().replacingOccurrences(of: "\u{2019}", with: "'") }
        guard keys.contains(where: english.contains) else { return nil }
        let kept = zip(words, keys).filter { !filler.contains($0.1) }.map(\.0)
        return kept.isEmpty || kept.count == words.count ? nil : kept
    }
}
