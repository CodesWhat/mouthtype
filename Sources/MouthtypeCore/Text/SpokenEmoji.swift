import Foundation

/// "thumbs up emoji" becomes "👍". Only the explicit "<name> emoji" form counts, for the names in `table`; the
/// model never picks an emoji on its own. A name preceded by a word that makes "emoji" a noun being talked about
/// ("this thumbs up emoji looks odd", "which fire emoji") is left as spoken. English only, and off unless the
/// Emoji switch is on.
struct SpokenEmoji: Sendable {
    static let stageName = "emoji"

    /// Words before the name that mark the phrase as a mention, not a request.
    static let mentionSignals: Set<String> = ["this", "that", "these", "those", "which", "what", "the"]

    /// Adjectives that can sit between a mention signal and the name ("this little fire emoji").
    static let mentionModifiers: Set<String> = [
        "little", "big", "small", "tiny", "huge", "new", "old", "same", "other", "first", "last", "whole", "entire",
        "funny", "weird", "silly", "odd", "default", "following",
    ]

    /// Words that qualify a name into a different, unsupported emoji ("blue heart emoji"). A name right after one of
    /// these is left as spoken instead of matching the shorter alias.
    static let nameQualifiers: Set<String> = [
        "blue", "green", "yellow", "orange", "purple", "black", "white", "pink", "brown", "grey", "gray", "red",
        "light", "dark", "sparkling", "beating", "flaming", "burning", "melting", "crying", "winking",
    ]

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
                        words[idx - 1].end == words[idx].start
                            || !Self.gapAllowed(chars, words[idx - 1].end, words[idx].start, hyphen: idx != last)
                    {
                        ok = false
                        break
                    }
                }
                if ok { hit = (last, entry.emoji); break }
            }
            guard let hit else { w += 1; continue }
            if Self.isMentionOrQualified(chars, words, at: w) {
                w = hit.last + 1
                continue
            }
            spans.append(TextSpan(range: words[w].start..<words[hit.last].end, replacement: hit.emoji))
            w = hit.last + 1
        }
        guard !spans.isEmpty else { return StageResult(text: text) }
        return SpanRewriter.apply(spans, to: chars, stage: Self.stageName)
    }

    /// Spaces, plus hyphens between the words of a name ("thumbs-up"). The word "emoji" itself needs spaces.
    private static func gapAllowed(_ chars: [Character], _ a: Int, _ b: Int, hyphen: Bool) -> Bool {
        guard a < b else { return false }
        return (a..<b).allSatisfy { TextScan.isSpace(chars[$0]) || (hyphen && chars[$0] == "-") }
    }

    /// True when the name at word `w` follows a qualifier word, or follows a mention signal with only modifiers
    /// between ("this little fire emoji").
    private static func isMentionOrQualified(_ chars: [Character], _ words: [ScanWord], at w: Int) -> Bool {
        var k = w - 1
        guard k >= 0, words[k].end < words[k + 1].start, TextScan.onlySpaces(chars, words[k].end, words[k + 1].start)
        else { return false }
        if nameQualifiers.contains(words[k].lower) { return true }
        while k >= 0, mentionModifiers.contains(words[k].lower) || nameQualifiers.contains(words[k].lower) {
            guard k > 0, words[k - 1].end < words[k].start, TextScan.onlySpaces(chars, words[k - 1].end, words[k].start)
            else { return false }
            k -= 1
        }
        return mentionSignals.contains(words[k].lower)
    }
}
