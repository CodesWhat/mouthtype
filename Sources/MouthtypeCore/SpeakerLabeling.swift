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
public struct SpeakerTurn: Sendable, Equatable {
    public var speaker: Int
    public var words: [WordTiming]

    public init(speaker: Int, words: [WordTiming]) {
        self.speaker = speaker
        self.words = words
    }

    public var label: String { "Speaker \(speaker)" }
    public var text: String { SubtitleFormatter.joined(words) }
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
    /// words alone, so text the words don't cover would silently drop out of a labeled transcript.
    public static func words(_ words: [WordTiming], cover text: String) -> Bool {
        func folded(_ value: String) -> String { String(value.lowercased().filter { !$0.isWhitespace }) }
        return !words.isEmpty && folded(words.map(\.word).joined()) == folded(text)
    }

    /// "Speaker 1: ..." for each turn, with a blank line between turns.
    public static func text(_ turns: [SpeakerTurn]) -> String {
        turns.map { "\($0.label): \($0.text)" }.joined(separator: "\n\n")
    }
}
