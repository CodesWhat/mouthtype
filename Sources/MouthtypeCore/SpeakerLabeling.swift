import Foundation

/// A stretch of one voice in a file, in seconds from the start. `speaker` is the diarizer's own id for that voice.
public struct SpeakerSpan: Sendable, Equatable {
    public var speaker: String
    public var start: Double
    public var end: Double

    public init(speaker: String, start: Double, end: Double) {
        self.speaker = speaker
        self.start = start
        self.end = end
    }
}

/// Consecutive words from one speaker. `speaker` counts from 1 in the order people first speak in the transcript.
public struct SpeakerTurn: Sendable, Codable, Equatable {
    public var speaker: Int
    public var words: [WordTiming]

    public init(speaker: Int, words: [WordTiming]) {
        self.speaker = speaker
        self.words = words
    }

    /// What this person was called after the run. It is only ever set through `rename`, so it is always clean.
    public private(set) var name: String?
    public var label: String { name ?? "Speaker \(speaker)" }
    public var text: String { SubtitleFormatter.joined(words) }

    /// Calls the speaker `raw`, cleaned by `SpeakerName`. A name with nothing left goes back to the number.
    public mutating func rename(_ raw: String) { name = SpeakerName.clean(raw) }
}

/// What a typed speaker name may hold before it goes into a transcript or a subtitle file.
public enum SpeakerName {
    public static let maximumCharacters = 60
    /// Subtitle markup: tags and the arrow of a time line, and the override codes and `\N` breaks some players read in SRT.
    private static let markup: Set<Unicode.Scalar> = ["<", ">", "{", "}", "\\"]
    /// The zero width non-joiner and joiner, which Persian and Indic names and joined emoji are spelled with.
    private static let joiners: Set<Unicode.Scalar> = ["\u{200C}", "\u{200D}"]
    /// Na, nna, ra, la, lla and ka. With a virama and a joiner each spells a Malayalam chillu the older way, which can end a
    /// word.
    private static let chilluConsonants: Set<Unicode.Scalar> = ["\u{0D28}", "\u{0D23}", "\u{0D30}", "\u{0D32}", "\u{0D33}", "\u{0D15}"]

    /// `raw` as one trimmed line of at most 60 characters with nothing invisible in it, or nil when nothing is left. A joiner
    /// stays between two letters or emoji or at the end of a Malayalam chillu, and the selector that draws an emoji as one
    /// stays too.
    public static func clean(_ raw: String) -> String? {
        var kept: [Unicode.Scalar] = []
        for scalar in raw.unicodeScalars {
            // Line breaks, tabs and the line and paragraph separators all count as whitespace.
            if scalar.properties.isWhitespace {
                kept.append(" ")
            } else if joiners.contains(scalar) || (scalar == "\u{FE0F}" && kept.last.map(isEmoji) == true) {
                kept.append(scalar)
            } else if isVisible(scalar), !markup.contains(scalar) {
                kept.append(scalar)
            }
        }
        let line = withoutStrayJoiners(kept).split(separator: " ").joined(separator: " ")
        // Again, as the cut can leave one at the end.
        let cut = withoutStrayJoiners(line.prefix(maximumCharacters).unicodeScalars).trimmingCharacters(in: .whitespaces)
        return cut.isEmpty ? nil : cut
    }

    private static func withoutStrayJoiners(_ scalars: some Sequence<Unicode.Scalar>) -> String {
        let scalars = Array(scalars)
        var result = String.UnicodeScalarView()
        for (index, scalar) in scalars.enumerated() {
            if joiners.contains(scalar), !(scalar == "\u{200D}" && endsInChilluConsonant(result)) {
                guard let before = result.last, isJoinable(before),
                    let after = scalars[(index + 1)...].first(where: { !joiners.contains($0) }), isJoinable(after)
                else { continue }
            }
            result.append(scalar)
        }
        return String(result)
    }

    /// True when `text` ends in one of the chillu consonants and a virama.
    private static func endsInChilluConsonant(_ text: String.UnicodeScalarView) -> Bool {
        let last = text.suffix(2)
        return last.last == "\u{0D4D}" && last.first.map(chilluConsonants.contains) == true
    }

    /// A letter, a mark such as a virama, or an emoji.
    private static func isJoinable(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .nonspacingMark, .spacingMark,
            .enclosingMark:
            true
        default: isEmoji(scalar)
        }
    }

    /// Digits, `#` and `*` carry the emoji property too, and are not what is meant here.
    private static func isEmoji(_ scalar: Unicode.Scalar) -> Bool { scalar.properties.isEmoji && scalar.value >= 0x2000 }

    private static func isVisible(_ scalar: Unicode.Scalar) -> Bool {
        // The blank Braille cell is a symbol that draws nothing.
        if scalar.properties.isDefaultIgnorableCodePoint || scalar == "\u{2800}" { return false }
        switch scalar.properties.generalCategory {
        case .control, .format, .surrogate, .privateUse, .unassigned: return false
        default: return true
        }
    }
}

/// Matches transcript words to the speaker spans a diarizer found, and turns the result into labeled text.
public enum SpeakerLabeling {
    /// The diarizer's speaker id for each word, or nil for every word when no span is usable. A word belongs to the span that
    /// covers its midpoint. When spans overlap, the one that started last wins, since that is the person who cut in. A word
    /// no span covers (a pause between speakers, or a gap the diarizer left) takes the speaker of the word before it, and
    /// leading ones take the first covered word's speaker.
    public static func assign(words: [WordTiming], spans: [SpeakerSpan]) -> [String?] {
        let usable = spans.filter { $0.start.isFinite && $0.end.isFinite && $0.end > $0.start }.sorted { $0.start < $1.start }
        guard !usable.isEmpty else { return Array(repeating: nil, count: words.count) }
        var covered: [String?] = words.map { word in
            guard word.start.isFinite, word.end.isFinite else { return nil }
            let midpoint = (word.start + word.end) / 2
            return usable.last { $0.start <= midpoint && midpoint <= $0.end }?.speaker
        }
        guard let first = covered.first(where: { $0 != nil }) ?? nil else { return covered }
        var previous = first
        for index in covered.indices {
            if let speaker = covered[index] { previous = speaker } else { covered[index] = previous }
        }
        return covered
    }

    /// Words grouped into turns, with the same speaker's neighboring words merged. Empty when no word could be matched.
    public static func turns(words: [WordTiming], spans: [SpeakerSpan]) -> [SpeakerTurn] {
        let assigned = assign(words: words, spans: spans)
        var numbers: [String: Int] = [:]
        var turns: [SpeakerTurn] = []
        var current: String?
        for (word, speaker) in zip(words, assigned) {
            guard let speaker else { continue }
            if numbers[speaker] == nil { numbers[speaker] = numbers.count + 1 }
            let number = numbers[speaker] ?? 0
            if speaker == current, !turns.isEmpty {
                turns[turns.count - 1].words.append(word)
            } else {
                turns.append(SpeakerTurn(speaker: number, words: [word]))
                current = speaker
            }
        }
        return turns
    }

    /// True when the words, joined, are the whole transcript text, ignoring case and spacing. Speaker labels are built from the
    /// words alone, so text the words don't cover would silently drop out of a labeled transcript. Spacing may differ, but not
    /// by a word break the transcript doesn't have: timing words "12", "/13", "/2026." would join as "12 /13 /2026." for the
    /// text "12/13/2026.", so they don't count as covering it. Neither does one entry "12 /13 /2026.".
    public static func words(_ words: [WordTiming], cover text: String) -> Bool {
        let spaced = Set(boundaries(of: text))
        var folded: [Character] = []
        var joined = ""
        for word in words {
            let body = word.word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            if !folded.isEmpty, !spaced.contains(folded.count), SubtitleFormatter.separator(before: body, after: joined) == " " {
                return false
            }
            // Spaces inside one entry are word breaks too, so they need the same support in the transcript.
            var pendingBreak = false
            for character in body.lowercased() {
                if character.isWhitespace {
                    pendingBreak = true
                    continue
                }
                if pendingBreak, !spaced.contains(folded.count) { return false }
                pendingBreak = false
                folded.append(character)
            }
            joined += body
        }
        return !folded.isEmpty && folded == Array(text.lowercased().filter { !$0.isWhitespace })
    }

    /// The offsets, in the text with its whitespace taken out, at which the text had whitespace.
    private static func boundaries(of text: String) -> [Int] {
        var count = 0
        var result: [Int] = []
        for character in text.lowercased() {
            if character.isWhitespace { result.append(count) } else { count += 1 }
        }
        return result
    }

    /// "Speaker 1: ..." for each turn, with a blank line between turns.
    public static func text(_ turns: [SpeakerTurn]) -> String {
        turns.map { "\($0.label): \($0.text)" }.joined(separator: "\n\n")
    }
}
