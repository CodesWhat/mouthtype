import Foundation

/// "thumbs up emoji" becomes "👍". Only the explicit "<name> emoji" form counts, for the names in `table`; the
/// model never picks an emoji on its own. A name preceded by a word that makes "emoji" a noun being talked about
/// ("this thumbs up emoji looks odd", "which fire emoji") is left as spoken. English only, and off unless the
/// Emoji switch is on.
struct SpokenEmoji: Sendable {
    static let stageName = "emoji"

    /// Words before the name that mark the phrase as a mention, not a request.
    static let mentionSignals: Set<String> = ["this", "that", "these", "those", "which", "what", "the"]

    /// Spoken name to character. A name may be several words. Matching is case-insensitive and longest name first.
    static let table: [String: String] = [
        "thumbs up": "👍", "thumbs down": "👎", "smiley face": "🙂", "smiley": "🙂", "smiling face": "😊",
        "grinning face": "😀", "grin": "😁", "laughing": "😆", "crying laughing": "😂", "tears of joy": "😂",
        "crying": "😢", "sad face": "😞", "winking face": "😉", "wink": "😉", "heart eyes": "😍", "cool": "😎",
        "sunglasses": "😎", "thinking face": "🤔", "thinking": "🤔", "shrug": "🤷", "facepalm": "🤦",
        "heart": "❤️", "red heart": "❤️", "broken heart": "💔", "fire": "🔥", "sparkles": "✨", "star": "⭐",
        "party popper": "🎉", "party": "🎉", "clapping hands": "👏", "clap": "👏", "folded hands": "🙏",
        "praying hands": "🙏", "raised hands": "🙌", "waving hand": "👋", "wave": "👋", "ok hand": "👌",
        "crossed fingers": "🤞", "muscle": "💪", "eyes": "👀", "hundred points": "💯", "check mark": "✅",
        "cross mark": "❌", "warning": "⚠️", "rocket": "🚀", "skull": "💀", "pizza": "🍕", "coffee": "☕",
        "sun": "☀️", "moon": "🌙", "rainbow": "🌈", "poop": "💩",
    ]

    private let entries: [(words: [String], emoji: String)]

    init(table: [String: String] = SpokenEmoji.table) {
        entries =
            table.map { (name: String, emoji: String) in
                (words: name.lowercased().split(separator: " ").map(String.init), emoji: emoji)
            }
            .sorted { $0.words.count > $1.words.count }
    }

    func apply(_ text: String) -> StageResult {
        let chars = Array(text)
        guard !chars.isEmpty else { return StageResult(text: text) }
        let lower = TextScan.lowered(chars)
        let words = TextScan.words(chars, lower)
        var spans: [TextSpan] = []
        var w = 0
        while w < words.count {
            var hit: (last: Int, emoji: String)?
            for entry in entries {
                let last = w + entry.words.count
                guard last < words.count else { continue }
                var ok = true
                for (offset, word) in (entry.words + ["emoji"]).enumerated() {
                    let idx = w + offset
                    if words[idx].lower != word { ok = false; break }
                    if offset > 0,
                        words[idx - 1].end == words[idx].start || !TextScan.onlySpaces(chars, words[idx - 1].end, words[idx].start)
                    {
                        ok = false
                        break
                    }
                }
                if ok { hit = (last, entry.emoji); break }
            }
            guard let hit else { w += 1; continue }
            if w > 0, words[w - 1].end < words[w].start, TextScan.onlySpaces(chars, words[w - 1].end, words[w].start),
                Self.mentionSignals.contains(words[w - 1].lower)
            {
                w = hit.last + 1
                continue
            }
            spans.append(TextSpan(range: words[w].start..<words[hit.last].end, replacement: hit.emoji))
            w = hit.last + 1
        }
        guard !spans.isEmpty else { return StageResult(text: text) }
        return SpanRewriter.apply(spans, to: chars, stage: Self.stageName)
    }
}
