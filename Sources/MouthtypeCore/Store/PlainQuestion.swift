import Foundation

/// Cuts an English question or request for a take down to the words worth searching for, for a search that found nothing
/// as typed.
public enum PlainQuestion {
    /// Articles, "and" and "or", common prepositions and pronouns.
    private static let small: Set<String> = [
        "a", "an", "the", "and", "or",
        "about", "at", "by", "for", "from", "in", "into", "of", "on", "over", "to", "with",
        "he", "her", "hers", "him", "his", "i", "it", "its", "me", "my", "our", "ours", "she", "that", "their", "them", "these",
        "they", "this", "those", "us", "we", "what", "which", "who", "whom", "you", "your",
    ]

    /// The words after the phrase that asked for them, without the small ones unless that leaves nothing. Nil when the
    /// search doesn't start with such a phrase or has nothing after it, so it isn't searched again.
    public static func keywords(in query: String) -> [String]? {
        let words = query.split(whereSeparator: \.isWhitespace)
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty }
        // "what did I say about", "when did I mention", "where did we talk about", "find the take about", "show me takes about".
        let question = #/(?:what|when|where) (?:did|have) (?:i|we) (?:(?:say|said|talk|talked) about|mention(?:ed)?(?: about(?= |$))?)/#
        let request = #/(?:find|show)(?: me)?(?: the| a| my| all)? takes? about/#
        let line = words.joined(separator: " ").lowercased()
        guard let phrase = line.prefixMatch(of: question)?.output ?? line.prefixMatch(of: request)?.output,
            line.dropFirst(phrase.count).first == " "
        else { return nil }
        let rest = words.dropFirst(phrase.split(separator: " ").count)
        let kept = rest.filter { !small.contains($0.lowercased()) }
        return kept.isEmpty ? Array(rest) : kept
    }
}
